/* aftertake_core.h: the C ABI of aftertake_core.dll (libaftertake_core.dylib / .so elsewhere).
 *
 * Written by hand against windows/core/src/ffi/mod.rs; a test there fails when the two disagree
 * (every exported function declared here, the struct's fields in the same order, the same constants).
 *
 * The rules of the boundary:
 *   - No callbacks: ask with aftertake_core_command, read numbers with aftertake_core_transport_snapshot
 *     (every frame is fine), drain what happened meanwhile with aftertake_core_poll_events.
 *   - Strings are UTF-8, NUL-terminated. A `char *` this library returns is yours to give back with
 *     aftertake_core_free_string, and only with that (not free()).
 *   - Errors are a stable code and a message: in a reply as {"ok":false,"error":{"code","message"}};
 *     after a function that returns a number, from aftertake_core_last_error on the same thread.
 *     Codes: io, decode, encode, unsupported_schema_version, invalid_name, engine_not_found, engine_spawn,
 *     engine_failed, engine_cancelled, engine_timed_out, invalid_audio, invalid_argument, no_project, internal.
 *   - A handle may be used from several threads at once; not after aftertake_core_destroy.
 *   - No panic or exception crosses the boundary.
 */
#ifndef AFTERTAKE_CORE_H
#define AFTERTAKE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Changes when a signature or AfterTakeTransportSnapshot's layout does. Compare with
 * aftertake_core_abi_version() before any other call. */
#define AFTERTAKE_CORE_ABI_VERSION 1u

/* pixel_format of aftertake_core_copy_spectrogram_tile */
#define AFTERTAKE_PIXEL_RGBA8 0
/* DirectXPixelFormat.B8G8R8A8UIntNormalized: what a Win2D CanvasBitmap takes */
#define AFTERTAKE_PIXEL_BGRA8 1

typedef struct AfterTakeCoreHandle AfterTakeCoreHandle;

/* The transport as the UI reads it every frame. 96 bytes, 8-byte aligned. */
typedef struct AfterTakeTransportSnapshot {
    uint64_t snapshot_seq;      /* counts the snapshots taken of this handle */
    double time;                /* seconds: the cursor (playing: what is leaving the speakers now) */
    double duration;            /* seconds */
    double loop_start;          /* the range that repeats; both 0 while nothing repeats */
    double loop_end;
    double speed;               /* 0.25 to 1 */
    double level_l;             /* the meter, 0 to 1 over -48 to 0 dBFS; 0 while stopped */
    double level_r;
    double output_latency;      /* seconds from a buffer being filled to its sound */
    uint32_t loaded_slots_mask; /* bit `slot` set: that slot has audio */
    int32_t active_slot;        /* 0 original, 1-9 fixes, 10 spare, 11 the finished song, 12-14 codec versions */
    uint8_t playing;
    uint8_t hearing_removed;    /* the difference of the active slot is heard */
    uint8_t looping;
    uint8_t loudness_match;
    uint8_t project_open;       /* 0: no project; every field but snapshot_seq is 0 */
    uint8_t reserved[3];
    uint32_t sample_rate;       /* the song's, Hz */
    uint32_t device_changes;    /* times the output device changed under the stream */
} AfterTakeTransportSnapshot;

#ifdef __cplusplus
static_assert(sizeof(AfterTakeTransportSnapshot) == 96, "AfterTakeTransportSnapshot is 96 bytes");
#else
_Static_assert(sizeof(AfterTakeTransportSnapshot) == 96, "AfterTakeTransportSnapshot is 96 bytes");
#endif

/* The ABI this library speaks. */
uint32_t aftertake_core_abi_version(void);

/* sizeof(AfterTakeTransportSnapshot) as the library was built. */
uint32_t aftertake_core_transport_snapshot_size(void);

/* Makes a handle. config_json: NULL, "" or a JSON object, every field optional:
 *   {"output":"device"|"headless"|"headless_clocked", "headless_sample_rate":48000, "headless_channels":2,
 *    "playhead_offset_ms":0, "lang":"ko", "engine_program":"...", "engine_args":["..."],
 *    "projects_dir":"...", "poll_ms":500}
 * On failure: NULL, and *err_out (when err_out is not NULL) is {"code","message"}, a string to free. */
AfterTakeCoreHandle *aftertake_core_create(const char *config_json, char **err_out);

/* Ends a handle (NULL is fine): playback stops, running engine commands are stopped, the project closes. */
void aftertake_core_destroy(AfterTakeCoreHandle *handle);

/* One command, e.g. {"type":"Seek","time":12.5}. The reply is a JSON object with "ok"; a string to free.
 *
 *   project    OpenProject{dir}  CloseProject  ReadJson{name}  WriteJson{name,value}
 *              WriteJson accepts only marks.json, app.json, session.json and beat.json.
 *              LoadAudioSlot{slot,path,channels?,sample_rate?}  ClearAudioSlot{slot}  LoadStem{index,path?}
 *   transport  Play  Pause  TogglePlay  Seek{time}  ClickTo{time}  GoToStart
 *              SetActive{slot,difference?}  SetLoop{range?,looping?}  SetSelection{range?}  SetMark{range?}
 *              SetLoudnessMatch{on}  SetSpeed{rate}  SetBandSolo{band?}  SetStemMix{solo,mute}
 *              SetPlayheadOffset{ms}  SetEasy{on}  LevelsAt{time?}  GetState
 *   analysis   ComputePeaks{slot,block_size?}  ComputeSpectrogram{slot,fft_size?,hop?,rows?,f_min?,f_max?,floor_db?}
 *   engine     StartMaster{allow_stale?,export_folder?} -> {"job":n} (open song, saved marks, no pending master or effect render)
 *              RunEngine{args,stdin?,timeout_seconds?} -> {"job":n}  CancelEngine{job}
 *   headless   Pump{frames}  SimulateDeviceChange{sample_rate,channels}
 *   link       StartLink{bind_host?,allow_lan?,port?,token_store_path?,cache_dir?,server_name?,pairing_seconds?,
 *              keepalive_seconds?,transcoder?}  StopLink  GetLinkStatus  RotateLinkPin{pairing_seconds?}
 *              OpenLinkPairing{seconds?}  CloseLinkPairing  RevokeLinkDevices{device_id?}
 *              (AfterTake Link, the iPhone app's HTTP server: the status has running, port, pin, pairing_open,
 *              connected, devices, tailscale_addresses, local_addresses, pairing_uri)
 *              By default bind to the first Tailscale address or 127.0.0.1 and admit only Tailscale
 *              and loopback peers. Without Tailscale, pairing_uri is null. Explicit allow_lan:true
 *              also permits plaintext private LAN peers and defaults to an IPv4 wildcard listener.
 *              An explicit bind_host overrides the listener address only. HTTP/1.1 requires Host.
 *
 * The song screen (markers, fixes, folds, the easy side, undo; AppModel on the Mac), on the same handle. A shell
 * showing the song screen sends these rather than the transport's own, which leave the screen's state behind:
 *   state      GetAppState -> the whole screen; texts as {"key","args","ko"} (catalogue keys)
 *   markers    AddMark  MarkRange{start,end}  SelectMark{id?,seek?}  CloseMark  OpenAdjacentMark{direction}
 *              OpenNextToChoose  DeleteMark{id}  UndoDelete  DismissDeleted{token}  MoveMark{id,start}
 *              BeginMarkDrag{id}  EndMarkDrag{id}  SetMarkTiming{id,start,end}  NudgeMark{delta,edge?}
 *              SetKind{id,kind}  SetNote{id,note}  SetAmount{id,amount}  SetKeep{id,keep}  ClearBand{id}
 *              Request{id}  CancelRequest{id}  RequestText{id}  RequestCopied  RemoveAiMarks{ids}
 *              MarksRecovery -> {"file":marks.json as it would be written now} (writes nothing)
 *   choosing   Choose{candidate?,mark?}  KeepOriginal{mark?}  ClearChoice{mark}  Archive{ids}  Unarchive{ids}
 *              Undo  Redo
 *   listening  PressDigit{digit}  ToggleAB  ToggleRemoved  ListenTo{candidate?,mark?,removed?,focus?}
 *              SetActiveSlot{slot}  ListenMaster  MasterRowTapped  ListenCodec{preset,around?}  SongSeek{time}
 *              SongClickTo{time}  SongTogglePlay  SongStop  SongSetSelection{range?}  SongSetSelectionBand{band?}
 *              SongSetLooping{on}  ToggleBandSolo
 *   folds      ToggleTakesFold  SetTakesFolded{folded}  SetShowSpectrum{on}  SetShowStems{on}
 *              SetNotesShown{shown}  SetNotePart{part?}  PickNote{part,pitch,start,end,mark?}
 *   easy       SetSongEasy{on}  EasyFix{mark,sound}  SetEasyLevel{mark,level}  EasyAccept{finding}
 *              EasyNudge{mark,earlier}  EasyOpen{mark}  EasyOpened  SetNoteWords{words}
 *   checkup    RunCheckup  AcceptFinding{id,note?}  DismissFinding{id}  ShowFindingAgain{id}  ResetDismissedFindings
 *   search     FindSimilar{mark}  AcceptSuggestion{mark,id}  AcceptAllSuggestions{mark}  UndoAcceptAll
 *              DismissSuggestion{id}  FindDonors{mark}  UseDonor{mark,id}  SetCardReference{mark,ref}
 *              SetHarmonics{mark,mode?}  ListenAt{start,end,padding?}
 *   stems      SeparateLocalStems{mode?,quality?,model?,accept_research_weights?}  RestoreStemsBackup
 *              ImportStems{paths,provider?,tool?,terms_url?,commercial_cleared?,sample_locked?}
 *              (mode vocals|4stems|6stems, default vocals; quality fast|precise, default fast; optional 4stems
 *              model subroformer|scnet|hybrid|htdemucs; requires accept_research_weights true; one stem job at a
 *              time; the state's "stems" has running, is_local_split, is_research_weights, quality,
 *              can_restore_backup and backup)
 *   retake     StartRetakeSession{mark}  RetakeGetState  RetakeRecordStart{latency_ms?}  RetakeRecordStop
 *              RetakeImportTake{path}  RetakeUpdate{active_take_id?,gain_db?,latency_comp_ms?,tail_fade_ms?,room_blend?}
 *              RetakeDeleteTake{id}  RetakePreview{solo?}  RetakeCommit  RetakeClose
 *   cards      SetCard{mark,kind,on?,amount?,cents?,shift_ms?,formant?,render?}  ResetCards{mark}
 *   other      SetMasterSettings{settings}  NudgeLyrics{delta}  ResetLyricsOffset  ReleaseChecklist{similar_matches?}
 *              RefreshMcp
 * The audio a song command asks for (a marker's fixes, the finished song) is read before its reply; the engine
 * commands it asks for (a card render, the song checkup, a local stem split or restore) start then, and their
 * engine_done says "app".
 *
 * Paths are project file names with forward slashes ("candidates/c1.wav"). A command that decodes audio or
 * computes a spectrogram takes as long as that takes: send it from a worker thread. */
char *aftertake_core_command(AfterTakeCoreHandle *handle, const char *cmd_json);

/* Fills *out with the transport as it is now. 0, or -1 on a NULL argument. */
int32_t aftertake_core_transport_snapshot(const AfterTakeCoreHandle *handle, AfterTakeTransportSnapshot *out);

/* What happened since the last call, oldest first: a JSON array ("[]" when nothing did); a string to free.
 *   {"type":"files_changed","dir":"...","files":["marks.json",...]}
 *   {"type":"engine_progress","job":n,"line":"..."} (latest unread line per job)
 *   {"type":"engine_done","job":n,"ok":true,"stdout":"...","stderr":"..."}
 *   {"type":"engine_done","job":n,"ok":false,"error":{"code","message"}}
 *     (one the song screen asked for also has "app":"render" with "mark_id", "app":"checkup", "app":"stems",
 *     "app":"stems_restore", or "app":"master" for StartMaster or a phone request)
 *   {"type":"playing_changed","playing":false,"time":s}
 *   {"type":"link_changed","what":"started|stopped|clients|pin|devices|pairing",...}  read GetLinkStatus
 *   {"type":"mobile_ops_applied","slug":"...","dir":"...","open":bool,"applied":n,"receipts":[...],"revision":"..."}
 * The song screen takes in the changed files and its engine results before they are returned; its own
 * writes (marks.json, app.json, session.json) are no files_changed. After either, read GetAppState. */
char *aftertake_core_poll_events(AfterTakeCoreHandle *handle);

/* Copies `count` blocks of a slot's waveform peaks (ComputePeaks first), from block `first`, into out_min
 * and out_max (each `count` floats; either may be NULL). Returns the blocks copied, or -1. */
int32_t aftertake_core_copy_peaks(const AfterTakeCoreHandle *handle, uint32_t slot, uint64_t first, uint32_t count,
                                  float *out_min, float *out_max);

/* Copies one tile of a slot's spectrogram (ComputeSpectrogram first) as opaque pixels, 4 bytes each, row by
 * row from the top, in the light ramp or (dark != 0) the dark one. Returns the bytes the tile takes
 * (width * height * 4) and sets *out_width and *out_height; the pixels are written only when out is not
 * NULL and capacity is at least that. -1 on an error. */
int32_t aftertake_core_copy_spectrogram_tile(const AfterTakeCoreHandle *handle, uint32_t slot, uint32_t tile,
                                             int32_t pixel_format, int32_t dark, uint8_t *out, size_t capacity,
                                             uint32_t *out_width, uint32_t *out_height);

/* Why the last call on this thread that returns a number gave -1 (or create gave NULL): {"code","message"},
 * a string to free; NULL when that call went well. */
char *aftertake_core_last_error(void);

/* Gives back a string this library returned. NULL is fine. */
void aftertake_core_free_string(char *text);

#ifdef __cplusplus
}
#endif

#endif /* AFTERTAKE_CORE_H */
