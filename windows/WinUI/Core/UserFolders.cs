// UserFolders.cs: where Windows keeps this user's application data.
//
// The core and the engine read %APPDATA% and %LOCALAPPDATA%. Environment.GetFolderPath asks the shell instead and
// does not see a test run's own values, so with it such a run would still open the real user's files.

using System;

namespace AfterTake.Core;

public static class UserFolders
{
    public static string Roaming => Of("APPDATA", Environment.SpecialFolder.ApplicationData);
    public static string Local => Of("LOCALAPPDATA", Environment.SpecialFolder.LocalApplicationData);

    private static string Of(string name, Environment.SpecialFolder folder) =>
        Environment.GetEnvironmentVariable(name) is { Length: > 0 } path ? path : Environment.GetFolderPath(folder);
}
