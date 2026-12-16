// EventPump.cs: the window's 16 ms tick (the transport's snapshot, the core's events) and its one refresh at a time.

using System;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Dispatching;

namespace AfterTake;

/// <summary>The core never calls back: a timer on the UI thread takes the transport's snapshot and drains the
/// events, and what they change is read again from the core.
///
/// A tick's handler is <c>async void</c>, as a timer's has to be, and it can be waiting (for a project to
/// open, for the state to be read) when the next tick comes: the snapshot and the events are still taken
/// every 16 ms, so the playhead keeps moving. What must not overlap is the refresh, and it does not:
/// <see cref="RefreshAsync"/> runs one round at a time, and a request made while a round runs makes it run
/// once more when that round is done, however many asked.</summary>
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
    private bool _refreshInFlight, _refreshPending;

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
        try
        {
            if (!_sink.Polling) return;
            if (_core.TrySnapshot(out TransportSnapshot snap)) _sink.Snapshot(snap);
            bool refresh = false;
            foreach (JsonObject ev in _core.PollEvents())
            {
                if (await _sink.EventAsync(ev)) refresh = true;
            }
            if (refresh) await RefreshAsync();
        }
        catch (Exception e)
        {
            App.LogCrash("EventPump.OnTick", e, e.Message);
        }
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
