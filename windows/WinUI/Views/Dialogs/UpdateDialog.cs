// UpdateDialog.cs: ask before downloading. Close the progress dialog before any unsaved-project prompt.

using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

internal static class UpdateDialog
{
    public static void OpenAllowedUrl(string url)
    {
        if (!UpdateChecker.IsAllowedUpdateUrl(url)) return;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Exception e) { UpdateInstaller.LogFailure("open release page", e); }
    }

    public static async Task ShowAsync(
        IWorkbench host,
        UpdateChecker checker,
        UpdateCheckResult? initialResult,
        Action<UpdateInfo?> onAvailable,
        Func<FileStream, UpdateInstallPlan, Task> install)
    {
        var installer = new UpdateInstaller();
        var body = new StackPanel { Spacing = 10, MinWidth = 360 };
        var versionText = new TextBlock
        {
            Text = Strings.T("현재 버전: %@", $"v{checker.CurrentVersion} (build {checker.CurrentBuild})"),
            Foreground = Ui.Brush("AfterTakeSubBrush"),
        };
        var statusText = new TextBlock { TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        var detailText = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush"), FontSize = 12 };
        var progress = new ProgressBar { IsIndeterminate = true, Visibility = Visibility.Collapsed };
        var notes = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        var scroll = new ScrollViewer
        {
            Content = notes,
            MaxHeight = 160,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Visibility = Visibility.Collapsed,
        };
        var autoToggle = new ToggleSwitch
        {
            Header = Strings.T("자동으로 업데이트 확인"),
            IsOn = checker.AutoCheck,
        };
        autoToggle.Toggled += (_, _) => checker.AutoCheck = autoToggle.IsOn;
        var privacyNote = new TextBlock
        {
            Text = Strings.T("하루에 한 번 GitHub 릴리스 정보만 확인하며, PC 정보는 보내지 않아요."),
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeSubBrush"),
            FontSize = 12,
        };
        var checkAgainBtn = new Button { Content = Strings.T("지금 다시 확인") };

        body.Children.Add(versionText);
        body.Children.Add(statusText);
        body.Children.Add(detailText);
        body.Children.Add(scroll);
        body.Children.Add(progress);
        body.Children.Add(checkAgainBtn);
        body.Children.Add(autoToggle);
        body.Children.Add(privacyNote);

        var dialog = new ContentDialog
        {
            Title = Strings.T("업데이트"),
            Content = body,
            PrimaryButtonText = Strings.T("다운로드 페이지 열기"),
            CloseButtonText = Strings.T("닫기"),
            DefaultButton = ContentDialogButton.Close,
            IsPrimaryButtonEnabled = false,
        };

        UpdateCheckResult? current = null;
        string targetUrl = UpdateChecker.DefaultReleasesUrl;
        UpdateInstallPlan? plan = null;
        using var lifetime = new CancellationTokenSource();
        var token = lifetime.Token;

        async Task ShowResultAsync(UpdateCheckResult? result)
        {
            plan = null;
            targetUrl = UpdateChecker.DefaultReleasesUrl;
            checkAgainBtn.IsEnabled = dialog.IsPrimaryButtonEnabled = false;
            dialog.PrimaryButtonText = Strings.T("다운로드 페이지 열기");
            statusText.Text = Strings.T("업데이트를 확인하는 중…");
            detailText.Text = "";
            scroll.Visibility = Visibility.Collapsed;
            progress.Visibility = Visibility.Visible;
            try { result ??= await checker.CheckAsync(manual: true, ct: token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            if (token.IsCancellationRequested || host.IsClosed) return;
            current = result;
            switch (result.Status)
            {
                case UpdateCheckStatus.Available when result.Update is UpdateInfo info:
                    string directory = AppContext.BaseDirectory;
                    var context = UpdateInstaller.DetectInstallContext(directory);
                    bool portable = context == UpdateInstallContext.Portable;
                    if (!portable && await Task.Run(() => installer.CanAutoInstall(info)))
                    {
                        try { plan = UpdateInstaller.BuildInstallPlan(context, directory, Environment.ProcessId); }
                        catch (ArgumentException e) { UpdateInstaller.LogFailure("install plan", e); }
                    }
                    if (token.IsCancellationRequested || host.IsClosed) return;
                    statusText.Text = Strings.T("새 버전 %@", $"v{info.Version} (build {info.Build})") + $"   ·   {Mb(info.InstallerSize)}";
                    var release = installer.ReleaseDetails(info);
                    notes.Text = release.Notes ?? "";
                    targetUrl = release.Url;
                    if (!string.IsNullOrWhiteSpace(notes.Text)) scroll.Visibility = Visibility.Visible;
                    if (plan is not null)
                    {
                        detailText.Text = Strings.T("설치 파일을 확인한 뒤 AfterTake를 닫고 업데이트해요.");
                        dialog.PrimaryButtonText = Strings.T("설치 후 다시 시작");
                    }
                    else detailText.Text = portable
                        ? Strings.T("포터블 버전은 다운로드 페이지에서 직접 업데이트해 주세요.")
                        : Strings.T("이 버전의 서명을 확인할 수 없어 다운로드 페이지에서만 업데이트할 수 있어요.");
                    onAvailable(info);
                    break;
                case UpdateCheckStatus.UpToDate:
                case UpdateCheckStatus.NotPublished:
                    statusText.Text = Strings.T("최신 버전을 사용 중이에요");
                    onAvailable(null);
                    break;
                default:
                    statusText.Text = Strings.T("업데이트를 확인하지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도하거나 릴리스 페이지를 열어 주세요.");
                    break;
            }
            progress.Visibility = Visibility.Collapsed;
            checkAgainBtn.IsEnabled = dialog.IsPrimaryButtonEnabled = true;
        }

        checkAgainBtn.Click += async (_, _) => await ShowResultAsync(null);
        dialog.Opened += async (_, _) => await ShowResultAsync(initialResult);
        var answer = await host.ShowDialogAsync(dialog);
        lifetime.Cancel();
        if (!host.IsClosed && answer == ContentDialogResult.Primary)
        {
            if (plan is not null && current?.Update is UpdateInfo info)
                await DownloadAsync(host, installer, info, plan, targetUrl, install);
            else OpenAllowedUrl(targetUrl);
        }
    }

    private static string Mb(long bytes) => $"{bytes / 1048576.0:N1} MB";

    private static async Task DownloadAsync(IWorkbench host, UpdateInstaller installer, UpdateInfo info,
        UpdateInstallPlan plan, string releaseUrl, Func<FileStream, UpdateInstallPlan, Task> install)
    {
        // What would stop Setup is said before the download, not after it. The window's own job runs from the install
        // folder too, so it is asked about first: it is no AI tool. All of it is asked again before Setup starts.
        if (host.Jobs.Busy)
        {
            host.Notify(Strings.T("진행 중인 작업이 끝나면 다시 업데이트해 주세요."), severity: InfoBarSeverity.Warning);
            return;
        }
        await UpdateLaunch.DownloadUnlessBlockedAsync(
            () => UpdateLaunch.PreDownloadBlocker(AppContext.BaseDirectory),
            blocked => host.Notify(UpdateLaunch.Message(blocked)),
            () => host.IsClosed ? Task.CompletedTask : ShowDownloadAsync(host, installer, info, plan, releaseUrl, install));
    }

    private static async Task ShowDownloadAsync(IWorkbench host, UpdateInstaller installer, UpdateInfo info,
        UpdateInstallPlan plan, string releaseUrl, Func<FileStream, UpdateInstallPlan, Task> install)
    {
        var bar = new ProgressBar { Minimum = 0, Maximum = 100 };
        var label = new TextBlock { Text = Strings.T("업데이트 다운로드 중…"), TextWrapping = TextWrapping.Wrap };
        var detail = new TextBlock { Foreground = Ui.Brush("AfterTakeSubBrush") };
        var body = new StackPanel { Spacing = 12, MinWidth = 340 };
        body.Children.Add(label);
        body.Children.Add(bar);
        body.Children.Add(detail);
        var dialog = new ContentDialog
        {
            Title = Strings.T("새 버전 %@", $"v{info.Version}"),
            Content = body,
            CloseButtonText = Strings.T("취소"),
            DefaultButton = ContentDialogButton.Close,
        };
        using var cancel = new CancellationTokenSource();
        var token = cancel.Token;
        FileStream? verified = null;
        bool failed = false;
        var progress = new Progress<UpdateDownloadProgress>(p =>
        {
            if (token.IsCancellationRequested || host.IsClosed || failed || verified is not null) return;
            bar.Value = 100.0 * p.BytesReceived / p.TotalBytes;
            detail.Text = $"{Mb(p.BytesReceived)} / {Mb(p.TotalBytes)}   ·   {bar.Value:N0}%";
            // A kept installer is verified first, and one that does not pass is downloaded again.
            label.Text = p.Verifying ? Strings.T("설치 파일과 서명을 확인하는 중…") : Strings.T("업데이트 다운로드 중…");
        });

        async Task Download()
        {
            try
            {
                string path = await installer.DownloadAndVerifyInstallerAsync(info, progress, token);
                verified = await Task.Run(() => UpdateInstaller.LockVerifiedInstaller(path, info), token);
                if (!token.IsCancellationRequested && !host.IsClosed) dialog.Hide();
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            catch (Exception e)
            {
                if (token.IsCancellationRequested || host.IsClosed) return;
                UpdateInstaller.LogFailure("download or verify", e);
                failed = true;
                bar.Visibility = detail.Visibility = Visibility.Collapsed;
                label.Text = Strings.T("다운로드 또는 서명 확인에 실패해 설치를 중단했어요.");
                dialog.PrimaryButtonText = Strings.T("다운로드 페이지 열기");
                dialog.CloseButtonText = Strings.T("닫기");
            }
        }
        Task pending = Task.CompletedTask;
        dialog.Opened += (_, _) => pending = Download();
        dialog.Closing += (_, _) => { if (verified is null) cancel.Cancel(); };
        try
        {
            var result = await host.ShowDialogAsync(dialog);
            if (verified is null) cancel.Cancel();
            await pending;
            if (host.IsClosed) return;
            if (failed && result == ContentDialogResult.Primary) OpenAllowedUrl(releaseUrl);
            else if (!failed && !token.IsCancellationRequested && verified is not null)
                await install(verified, plan);
        }
        finally { verified?.Dispose(); }
    }
}
