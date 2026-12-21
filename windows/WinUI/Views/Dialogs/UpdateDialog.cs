// UpdateDialog.cs: in-app update check, result display, automatic-check toggle, and safe browser download link.

using System;
using System.Diagnostics;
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
        catch { }
    }

    public static async Task<UpdateInfo?> ShowAsync(
        FrameworkElement root,
        UpdateChecker checker,
        UpdateCheckResult? initialResult,
        Action<UpdateInfo?> onAvailable)
    {
        var body = new StackPanel { Spacing = 10, MinWidth = 400 };
        var versionText = new TextBlock
        {
            Text = Strings.T("현재 버전: %@", $"v{checker.CurrentVersion} (build {checker.CurrentBuild})"),
            Foreground = Ui.Brush("AfterTakeSubBrush"),
        };
        var statusText = new TextBlock { TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        var detailText = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush"), FontSize = 12 };
        var progress = new ProgressBar { IsIndeterminate = true, Visibility = Visibility.Collapsed };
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
        body.Children.Add(progress);
        body.Children.Add(checkAgainBtn);
        body.Children.Add(autoToggle);
        body.Children.Add(privacyNote);

        var dialog = new ContentDialog
        {
            RequestedTheme = Ui.Theme,
            Title = Strings.T("업데이트"),
            Content = body,
            PrimaryButtonText = Strings.T("다운로드 페이지 열기"),
            CloseButtonText = Strings.T("닫기"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = root.XamlRoot,
        };

        UpdateCheckResult? current = initialResult;
        string targetUrl = UpdateChecker.DefaultReleasesUrl;

        void ApplyResult(UpdateCheckResult? result)
        {
            current = result;
            progress.Visibility = Visibility.Collapsed;
            checkAgainBtn.IsEnabled = true;
            if (result is null)
            {
                statusText.Text = Strings.T("업데이트를 확인하는 중…");
                detailText.Text = "";
                dialog.PrimaryButtonText = Strings.T("다운로드 페이지 열기");
                targetUrl = UpdateChecker.DefaultReleasesUrl;
                return;
            }
            switch (result.Status)
            {
                case UpdateCheckStatus.Available when result.Update is UpdateInfo info:
                    statusText.Text = Strings.T("새 버전 %1$@을(를) 사용할 수 있어요 (현재 %2$@)",
                        $"v{info.Version} (build {info.Build})",
                        $"v{checker.CurrentVersion} (build {checker.CurrentBuild})");
                    detailText.Text = Strings.T("SHA-256: %@", info.InstallerSha256);
                    dialog.PrimaryButtonText = Strings.T("업데이트하기");
                    targetUrl = UpdateChecker.IsAllowedUpdateUrl(info.ReleaseNotesUrl)
                        ? info.ReleaseNotesUrl
                        : info.InstallerUrl;
                    onAvailable(info);
                    break;
                case UpdateCheckStatus.UpToDate:
                case UpdateCheckStatus.NotPublished:
                    statusText.Text = Strings.T("최신 버전을 사용 중이에요");
                    detailText.Text = "";
                    dialog.PrimaryButtonText = Strings.T("다운로드 페이지 열기");
                    targetUrl = UpdateChecker.DefaultReleasesUrl;
                    onAvailable(null);
                    break;
                default:
                    statusText.Text = Strings.T("업데이트를 확인하지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도하거나 릴리스 페이지를 열어 주세요.");
                    detailText.Text = result.ErrorDetail ?? "";
                    dialog.PrimaryButtonText = Strings.T("다운로드 페이지 열기");
                    targetUrl = UpdateChecker.DefaultReleasesUrl;
                    break;
            }
        }

        async Task RunCheckAsync()
        {
            checkAgainBtn.IsEnabled = false;
            progress.Visibility = Visibility.Visible;
            statusText.Text = Strings.T("업데이트를 확인하는 중…");
            detailText.Text = "";
            UpdateCheckResult res = await checker.CheckAsync(manual: true);
            ApplyResult(res);
        }

        checkAgainBtn.Click += async (_, _) => await RunCheckAsync();
        dialog.Loaded += async (_, _) =>
        {
            if (current is null) await RunCheckAsync();
            else ApplyResult(current);
        };

        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            OpenAllowedUrl(targetUrl);

        return current?.Status == UpdateCheckStatus.Available ? current.Update : null;
    }
}
