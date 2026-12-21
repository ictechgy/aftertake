// EventPump.cs: the window's 16 ms tick (the transport's snapshot, the core's events) and its one refresh at a time.

using System;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Dispatching;

namespace AfterTake;

/// <summary>The dispatcher schedules one background read at a time. Events are delivered on the UI
/// thread in order, including when a command pauses polling while a read is in flight.</summary>
internal sealed class EventPump
{
    /// <summary>Where a tick's findings go (the window).</summary>
    internal interface ISink
    {
        /// <summary>False while the window is closed or a blocking command holds the core: the tick is skipped,
        /// and the events stay queued in the core until the next one.</summary>
        bool Polling { get; }

        /// <summary>False with no project open (or the window closed): there is no state to read.</summary>
        bool Refreshable { get; }

        /// <summary>The transport as it is this frame.</summary>
        void Snapshot(TransportSnapshot snap);

        /// <summary>One event of the core's. True when the state is to be read again after this tick's events.</summary>
        Task<bool> EventAsync(JsonObject ev);

        /// <summary>One round of reading the state and drawing it.</summary>
        Task RefreshOnceAsync();
    }

    private readonly AfterTakeCoreClient _core;
    private readonly ISink _sink;
    private DispatcherQueueTimer? _timer;
    private bool _refreshInFlight, _refreshPending, _reading;
    private readonly System.Collections.Generic.Queue<JsonObject> _pending = new();

    public EventPump(AfterTakeCoreClient core, DispatcherQueue queue, ISink sink)
    {
        _core = core;
        _sink = sink;
        _timer = queue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(16);
        _timer.Tick += OnTick;
    }

    public void Start() => _timer?.Start();

    public void Stop()
    {
        _timer?.Stop();
        _timer = null;
    }

    /// <summary>A refresh was asked for while a round was running: that round's result is already old, so it
    /// is not drawn and another round follows.</summary>
    public bool RefreshPending => _refreshPending;

    private async void OnTick(DispatcherQueueTimer sender, object args)
    {
        if (_reading || !_sink.Polling) return;
        _reading = true;
        try
        {
            if (_pending.Count == 0)
            {
                var batch = await Task.Run(() =>
                {
                    bool ready = _core.TrySnapshot(out TransportSnapshot snap);
                    return (ready, snap, events: _core.PollEvents());
                });
                if (_timer is null) return;
                foreach (var ev in batch.events) _pending.Enqueue(ev);
                if (batch.ready && _sink.Polling) _sink.Snapshot(batch.snap);
            }
            bool refresh = false;
            while (_sink.Polling && _pending.TryDequeue(out var ev))
                refresh |= await _sink.EventAsync(ev);
            if (refresh) await RefreshAsync();
        }
        catch (Exception e)
        {
            if (_timer is not null) App.LogCrash("EventPump.OnTick", e, e.Message);
        }
        finally { _reading = false; }
    }

    /// <summary>Reads the state again, single-flight: at most one round runs, and at most one more is owed.</summary>
    public async Task RefreshAsync()
    {
        if (!_sink.Refreshable) return;
        if (_refreshInFlight) { _refreshPending = true; return; }
        _refreshInFlight = true;
        try
        {
            do
            {
                _refreshPending = false;
                await _sink.RefreshOnceAsync();
            } while (_refreshPending && _sink.Refreshable);
        }
        finally { _refreshInFlight = false; }
    }
}
