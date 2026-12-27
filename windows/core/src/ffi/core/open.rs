//! Opening and closing a project (a song or a beat), and reading a project's audio. What takes time is
//! done with the handle's lock let go; the session is swapped under it, with its generation advanced, so
//! a read that began before the swap cannot publish into the project opened after it.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

use serde_json::{json, Value};

use crate::app::SongApp;
use crate::audio::transport::Transport;
use crate::audio::{Pcm, Player};
use crate::beat::app::BeatApp;
use crate::error::{CoreError, Result};
use crate::files::names::refuse_relative;
use crate::files::{cache, ProjectFiles};
use crate::link::project::slug_of;
use crate::model::{ProjectKind, ProjectMeta};

use super::inner::Session;
use super::jobs::AppJob;
use super::poll::WATCHED_FILES;
use super::{invalid, Core};

impl Core {
    #[allow(dead_code)]
    pub(super) fn open_project(&self, dir: &Path) -> Result<Value> {
        self.open_project_with_force(dir, false)
    }

    pub(super) fn open_project_with_force(&self, dir: &Path, force: bool) -> Result<Value> {
        let files = ProjectFiles::new(dir);
        let kind = files.read_checked::<ProjectKind>("project.json")?;
        if kind.as_ref().is_some_and(ProjectKind::is_beat) {
            return self.open_beat_project(dir, force);
        }
        let meta: ProjectMeta = files.read_checked("project.json")?.ok_or_else(|| CoreError::io(files.path("project.json"), std::io::Error::new(std::io::ErrorKind::NotFound, "no project.json: not a project folder")))?;
        if !(1..=384_000).contains(&meta.sample_rate) || !(1..=8).contains(&meta.channels) {
            return Err(CoreError::InvalidAudio { message: format!("project.json says {} Hz and {} channels", meta.sample_rate, meta.channels) });
        }
        if let Some(why) = refuse_relative(&meta.audio) {
            return Err(CoreError::InvalidName { name: meta.audio.clone(), why });
        }
        // the song is decoded with the lock let go: a snapshot asked for meanwhile still sees the old state
        let audio = Pcm::load(&files.path(&meta.audio), &cache::cache_dir(dir))?;
        if (audio.sample_rate() - meta.sample_rate as f64).abs() > 0.5 {
            return Err(CoreError::InvalidAudio { message: format!("{} is at {} Hz, project.json says {}", meta.audio, audio.sample_rate(), meta.sample_rate) });
        }
        let player = Arc::new(Player::with_output(audio.sample_rate(), audio.channels(), self.kind.clone()));
        if let Some(ms) = self.config.playhead_offset_ms {
            player.set_playhead_offset_ms(ms);
        }
        let duration = if meta.duration > 0.0 { meta.duration } else { audio.duration() };
        let frames = audio.frames();
        player.set_source(0, Some(audio));
        let mut transport = Transport::new(player, duration);
        // From the first read until the previous screen finishes saving, Link cannot
        // decide this directory is closed and start a competing read-modify-write.
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        crate::link::ops::recover_pending_link_commit(dir)?;
        // the song screen reads its files (markers, fixes, the 완성본); the audio it asks for is read below.
        // It is the same screen as before: the same song opened again keeps its undo, as on the Mac.
        let (mut app, saved_old_renders) = {
            let mut inner = self.lock();
            let extracted = match inner.session.as_mut() {
                Some(old) => {
                    let keep_all_queued = !force || !old.app.has_unsaved_marks();
                    old.app.release_with_force(&old.transport, force)?;
                    let active_render = old.app_jobs.iter().find_map(|(id, job)| match job {
                        AppJob::Render { mark_id, archive_token } => {
                            Some((*id, mark_id.clone(), archive_token.clone()))
                        }
                        _ => None,
                    });
                    let queued = if keep_all_queued {
                        old.app.take_pending_render_queue()
                    } else {
                        old.app.take_committed_pending_render_queue()
                    };
                    let pending_unarchive = old.app.take_pending_unarchives();
                    let old_root = old.root.clone();
                    Some((std::mem::take(&mut old.app), old_root, active_render, queued, pending_unarchive))
                }
                None => None,
            };
            match extracted {
                Some((taken_app, old_root, active_render, queued, pending_unarchive)) => {
                    for (cid, tok) in pending_unarchive {
                        if let Some(existing) = inner.pending_unarchive.iter_mut().find(|(r, c, _)| r == &old_root && c == &cid) {
                            existing.2 = tok;
                        } else {
                            inner.pending_unarchive.push((old_root.clone(), cid, tok));
                        }
                    }
                    (taken_app, Some((old_root, active_render, queued)))
                }
                None => (SongApp::new(), None),
            }
        };
        if let Err(e) = app.open_with_force(dir, &mut transport, force) {
            // the song on screen stays: its screen goes back to it
            if let Some(old) = self.lock().session.as_mut() {
                let root = old.root.clone();
                let _ = app.open_with_force(&root, &mut old.transport, true);
                if let Some((_, active_render, queued)) = saved_old_renders {
                    let active_mark = active_render
                        .filter(|(id, _, _)| old.app_jobs.contains_key(id))
                        .map(|(_, m, _)| m);
                    app.adopt_detached_renders(active_mark, queued);
                }
                old.app = app;
            }
            self.drain_app();
            return Err(e);
        }

        // the files as they are now: only what changes after this is an event
        let mut files = files;
        for name in WATCHED_FILES {
            files.changed(name);
        }
        let mut session = Session {
            root: dir.to_path_buf(),
            files,
            meta,
            transport,
            looked: Instant::now(),
            last_deferred_retry: Instant::now() - std::time::Duration::from_secs(1),
            peaks: HashMap::new(),
            spectrograms: HashMap::new(),
            app,
            app_jobs: HashMap::new(),
            retake: None,
            link_print: 0,
            link_revision: None,
        };
        let (old, old_beat) = {
            let mut inner = self.lock();
            if let Some((old_root, active_render, queued)) = saved_old_renders {
                let live_active = active_render.filter(|(id, _, _)| {
                    inner.session.as_ref().is_some_and(|old| old.app_jobs.contains_key(id))
                });
                Self::detach_render_state(&mut inner, &old_root, live_active, queued);
            }
            if let Some(pos) = inner.detached_renders.iter().position(|q| q.root == dir) {
                let q = inner.detached_renders.remove(pos);
                let active_mark = if let (Some(job_id), Some(mark_id)) = (q.active_job, q.active_mark_id) {
                    session.app_jobs.insert(
                        job_id,
                        AppJob::Render {
                            mark_id: mark_id.clone(),
                            archive_token: q.active_archive_token,
                        },
                    );
                    Some(mark_id)
                } else {
                    None
                };
                session.app.adopt_detached_renders(active_mark, q.pending_marks.into_iter().collect());
            }
            let mut adopt_unarchive = Vec::new();
            inner.pending_unarchive.retain(|(r, cid, tok)| {
                if r == dir {
                    adopt_unarchive.push((cid.clone(), tok.clone()));
                    false
                } else {
                    true
                }
            });
            if !adopt_unarchive.is_empty() {
                session.app.adopt_pending_unarchives(adopt_unarchive);
                session.app.retry_pending_unarchives();
                session.absorb_own_writes();
            }
            inner.session_gen += 1;
            let reply = json!({"project": session.state()["project"], "frames": frames});
            let replaced = (inner.session.replace(session), inner.beat.take());
            (replaced, reply)
        };
        let ((old, old_beat), reply) = (old, old_beat);
        self.reset_file_poll_clock();
        drop(old_beat);
        if let Some(mut old) = old {
            // already flushed in release_with_force: tear down cleanly without re-failing
            let _ = old.app.close_project(&mut old.transport, true);
            if let Some(server) = self.link_server() {
                server.broadcast_change(Some(&slug_of(&old.root)));
            }
        }
        self.drain_detached_renders();
        self.drain_app();
        self.sync_link();
        Ok(reply)
    }

    fn open_beat_project(&self, dir: &Path, force: bool) -> Result<Value> {
        let mut beat = BeatApp::open(dir)?;
        if !(1..=384_000).contains(&beat.meta.sample_rate) || !(1..=8).contains(&beat.meta.channels) {
            return Err(CoreError::InvalidAudio { message: format!("beat project.json says {} Hz and {} channels", beat.meta.sample_rate, beat.meta.channels) });
        }
        for name in WATCHED_FILES { beat.files.changed(name); }
        let state = beat.state_json();
        let project = state["project"].clone();
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        self.close_project_locked(force, true)?;
        self.lock().beat = Some(beat);
        self.reset_file_poll_clock();
        self.drain_detached_renders();
        self.drain_app();
        self.sync_link();
        Ok(json!({"project": project, "kind": "beat", "beat": state}))
    }

    pub(super) fn close_project(&self, force: bool) -> Result<()> {
        self.close_project_inner(force, true)
    }

    pub(super) fn close_project_for_drop(&self) {
        if self.close_project_inner(false, false).is_err() {
            let _ = self.close_project_inner(true, false);
        }
    }

    fn close_project_inner(&self, force: bool, detach_and_drain: bool) -> Result<()> {
        let _transition = self.project_access.transition.write().unwrap_or_else(|e| e.into_inner());
        self.close_project_locked(force, detach_and_drain)?;
        if detach_and_drain {
            self.drain_detached_renders();
        }
        Ok(())
    }

    fn close_project_locked(&self, force: bool, detach_renders: bool) -> Result<()> {
        let (old, old_beat) = {
            let mut inner = self.lock();
            if !force {
                if let Some(s) = inner.session.as_mut() {
                    if !s.app.flush(&s.transport) {
                        return Err(CoreError::io(
                            s.files.path("marks.json"),
                            std::io::Error::other("marks.json을 저장하지 못했어요"),
                        ));
                    }
                }
            }
            let detached = if detach_renders {
                inner.session.as_mut().and_then(|s| {
                    let pending_unarchive = s.app.take_pending_unarchives();
                    let old_root = s.root.clone();
                    let keep_all_queued = !force || !s.app.has_unsaved_marks();
                    let active_render = s.app_jobs.iter().find_map(|(id, job)| match job {
                        AppJob::Render { mark_id, archive_token } => {
                            Some((*id, mark_id.clone(), archive_token.clone()))
                        }
                        _ => None,
                    });
                    let queued = if keep_all_queued {
                        s.app.take_pending_render_queue()
                    } else {
                        s.app.take_committed_pending_render_queue()
                    };
                    (active_render.is_some() || !queued.is_empty() || !pending_unarchive.is_empty())
                        .then_some((old_root, active_render, queued, pending_unarchive))
                })
            } else {
                None
            };
            if let Some((old_root, active_render, queued, pending_unarchive)) = detached {
                for (cid, tok) in pending_unarchive {
                    if let Some(existing) = inner.pending_unarchive.iter_mut().find(|(r, c, _)| r == &old_root && c == &cid) {
                        existing.2 = tok;
                    } else {
                        inner.pending_unarchive.push((old_root.clone(), cid, tok));
                    }
                }
                Self::detach_render_state(&mut inner, &old_root, active_render, queued);
            }
            inner.session_gen += 1;
            (inner.session.take(), inner.beat.take())
        };
        if let Some(beat) = old_beat {
            beat.mixer.lock().unwrap_or_else(|e| e.into_inner()).pause();
            drop(beat);
        }
        if let Some(mut s) = old {
            let pending_master = {
                let mut master = self.link_master.lock().unwrap_or_else(|e| e.into_inner());
                if master.as_ref().is_some_and(|(dir, _)| dir == &s.root) {
                    master.take()
                } else {
                    None
                }
            };
            if let Some((dir, Some((client_id, op_id)))) = pending_master {
                let _ = crate::link::ops::revoke_undispatched_link_triggers(&dir, &client_id, &[op_id.as_str()]);
            }
            if !detach_renders {
                let undispatched = s.app.take_undispatched_link_renders();
                if !undispatched.is_empty() {
                    let mut by_client: std::collections::BTreeMap<String, Vec<String>> = std::collections::BTreeMap::new();
                    for (client_id, op_id) in undispatched {
                        by_client.entry(client_id).or_default().push(op_id);
                    }
                    for (client_id, op_ids) in by_client {
                        let refs: Vec<&str> = op_ids.iter().map(String::as_str).collect();
                        let _ = crate::link::ops::revoke_undispatched_link_triggers(&s.root, &client_id, &refs);
                    }
                }
            }
            let _ = s.app.close_project(&mut s.transport, true);
            s.transport.stop();
            if let Some(server) = self.link_server() {
                server.broadcast_change(Some(&slug_of(&s.root)));
            }
        }
        Ok(())
    }

    /// Decodes or maps a project audio file with the lock let go.
    pub(super) fn read_audio(&self, generation: u64, name: &str, channels: Option<usize>, sample_rate: Option<f64>) -> Result<Pcm> {
        let (path, cache_dir, rate) = self.with_current(generation, |s| Ok((s.path(name)?, cache::cache_dir(&s.root), s.player().sample_rate())))?;
        let raw = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("f32"));
        let pcm = if raw {
            // an engine-owned raw file: never mapped where it is (the engine must be able to replace it)
            let channels = channels.ok_or_else(|| invalid("a raw float32 file needs its channel count"))?;
            Pcm::map_engine_file(&path, &cache_dir, channels, sample_rate.unwrap_or(rate))?
        } else {
            Pcm::load(&path, &cache_dir)?
        };
        if (pcm.sample_rate() - rate).abs() > 0.5 {
            // every slot is read at the same frame: another rate would play at another speed, off the song
            return Err(CoreError::InvalidAudio { message: format!("{name} is at {} Hz, the song at {rate}", pcm.sample_rate()) });
        }
        Ok(pcm)
    }
}
