// DialogQueue.cs: one dialog at a time. A XamlRoot throws on a second ContentDialog, so a window's dialogs wait
// here for the one in front to close.

using System;
using System.Threading;
using System.Threading.Tasks;

namespace AfterTake.Core;

public sealed class DialogQueue
{
    private readonly SemaphoreSlim _turn = new(1, 1);
    private int _asked;

    /// <summary>A dialog is open or waiting to be.</summary>
    public bool Busy => Volatile.Read(ref _asked) > 0;

    /// <summary>Shows a dialog once those asked for before it are closed. <paramref name="wanted"/> is looked at
    /// when its turn comes: a dialog the window no longer wants is not shown, and the answer is the default. What
    /// <paramref name="show"/> throws goes to the caller, and the next in line still gets its turn.
    /// A dialog must not wait for another one asked for from inside it: that one comes only after it closes.</summary>
    public async Task<T?> RunAsync<T>(Func<Task<T>> show, Func<bool>? wanted = null)
    {
        Interlocked.Increment(ref _asked);
        try
        {
            await _turn.WaitAsync();
            try { return wanted?.Invoke() == false ? default : await show(); }
            finally { _turn.Release(); }
        }
        finally { Interlocked.Decrement(ref _asked); }
    }
}
