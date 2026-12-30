// FeedbackDialog.cs: in-app feedback and bug-report dialog posting directly to FeedbackClient.DefaultEndpointUrl.
// Matches Mac FeedbackSheet without requiring a GitHub account.

using System;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

internal static class FeedbackDialog
{
    private static bool TryCopyText(string text)
    {
        for (int attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                var data = new DataPackage();
                data.SetText(text);
                Clipboard.SetContent(data);
                return true;
            }
            catch (Exception e) when (e is COMException or UnauthorizedAccessException or InvalidOperationException) { }
        }
        return false;
    }

    private static string CategoryLabel(FeedbackCategory category) => category switch
    {
        FeedbackCategory.Bug => T("버그 제보"),
        FeedbackCategory.Feature => T("기능 제안"),
        _ => T("일반 문의"),
    };

    public static async Task ShowAsync(IWorkbench host)
    {
        FeedbackCategory selected = FeedbackCategory.Bug;
        bool sending = false;
        bool sent = false;
        CancellationTokenSource? cts = null;
        string locale = App.LanguageTag();
        string diagPreview = FeedbackClient.DiagnosticsPreview(locale: locale);

        var categories = new[] { FeedbackCategory.Bug, FeedbackCategory.Feature, FeedbackCategory.Question };
        var categoryHost = new Border();

        var messageBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Height = 132,
            PlaceholderText = T("어떤 점이 불편했거나 바라는 점이 있는지 편하게 적어 주세요. (최소 5자)"),
        };
        ScrollViewer.SetVerticalScrollBarVisibility(messageBox, ScrollBarVisibility.Auto);
        AutomationProperties.SetName(messageBox, T("내용"));
        AutomationProperties.SetAutomationId(messageBox, "Feedback.Message");

        var sizeWarning = Label(T("내용이 너무 길어요. 글자 수를 조금 줄인 뒤 다시 보내 주세요."), 11.5, color: "AfterTakeAccentTextBrush");
        sizeWarning.Visibility = Visibility.Collapsed;
        var counterLabel = Label($"0 / {FeedbackClient.MaxMessageLength}", 11.5, color: "AfterTakeSubBrush");
        counterLabel.HorizontalAlignment = HorizontalAlignment.Right;

        var contactBox = new TextBox
        {
            PlaceholderText = T("답변 받을 이메일 (선택)"),
        };
        AutomationProperties.SetName(contactBox, T("답변 받을 이메일 (선택)"));
        AutomationProperties.SetAutomationId(contactBox, "Feedback.Contact");

        var contactWarning = Label(T("연락처는 최대 200자까지 입력할 수 있어요."), 11.5, color: "AfterTakeAccentTextBrush");
        contactWarning.Visibility = Visibility.Collapsed;

        var diagToggle = new CheckBox
        {
            Content = T("앱 버전 및 OS 정보 함께 보내기"),
            IsChecked = true,
        };
        var diagLine = Label(diagPreview, 11.5, color: "AfterTakeSubBrush");
        diagLine.FontFamily = new FontFamily("Consolas");
        diagLine.Margin = new Thickness(28, 0, 0, 0);
        var privacyLine = Label(T("곡 파일·경로·프로젝트 이름은 절대 보내지 않아요."), 11.5, color: "AfterTakeSubBrush");
        privacyLine.Margin = new Thickness(28, 0, 0, 0);
        var diagCard = StudioWell(Column(4, diagToggle, diagLine, privacyLine), 10);

        var errorText = Label("", 12, color: "AfterTakeAccentTextBrush");
        var copyBtn = OutlineButton(T("내용 복사"));
        var errorCard = new Border
        {
            Background = Ui.Brush("AfterTakeMarkSoftBrush"),
            BorderBrush = Ui.Brush("AfterTakeEdgeBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
            Padding = new Thickness(10, 8, 10, 8),
            Visibility = Visibility.Collapsed,
            Child = Across(8, (errorText, -1), (copyBtn, 0)),
        };

        var statusRow = Row(8, new ProgressRing { IsActive = true, Width = 14, Height = 14 }, Label(T("보내는 중…"), 12, color: "AfterTakeSubBrush"));
        statusRow.Visibility = Visibility.Collapsed;

        var issuesBtn = QuietButton(T("GitHub Issues 열기…"), () => UpdateDialog.OpenAllowedUrl(FeedbackClient.DefaultIssuesUrl));

        var subtitle = Label(T("GitHub 계정 없이도 바로 의견을 보낼 수 있어요."), 12.5, color: "AfterTakeSubBrush");
        var body = Column(10,
            subtitle,
            categoryHost,
            Column(4, messageBox, Across(8, (sizeWarning, -1), (counterLabel, 0))),
            Column(4, contactBox, contactWarning),
            diagCard,
            errorCard,
            statusRow,
            issuesBtn);
        body.MinWidth = 420;

        var dialog = new ContentDialog
        {
            Title = T("문의 · 버그 제보"),
            Content = new ScrollViewer { Content = body, MaxHeight = Math.Clamp(host.Root.ActualHeight - 220, 220, 560) },
            PrimaryButtonText = T("보내기"),
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.None,
            IsPrimaryButtonEnabled = false,
        };

        void RefreshCategories()
        {
            int idx = Array.IndexOf(categories, selected);
            var seg = SegmentedControl(
                categories.Select(CategoryLabel).ToArray(),
                Math.Max(0, idx),
                i =>
                {
                    if (sending) return;
                    selected = categories[Math.Clamp(i, 0, categories.Length - 1)];
                    RefreshCategories();
                    UpdateValidation();
                });
            categoryHost.Child = seg;
        }

        void UpdateValidation()
        {
            int count = FeedbackClient.CountRunes(messageBox.Text.Trim());
            var payload = FeedbackClient.CreatePayload(
                selected,
                UiText.Lines(messageBox.Text),
                contactBox.Text,
                diagToggle.IsChecked == true,
                locale: locale);
            bool tooLarge = payload is not null && !FeedbackClient.FitsPayloadBudget(payload);
            sizeWarning.Visibility = tooLarge ? Visibility.Visible : Visibility.Collapsed;
            counterLabel.Text = $"{count} / {FeedbackClient.MaxMessageLength}";
            counterLabel.Foreground = Ui.Brush(count > FeedbackClient.MaxMessageLength || tooLarge ? "AfterTakeAccentTextBrush" : "AfterTakeSubBrush");
            bool contactTooLong = FeedbackClient.CountRunes(contactBox.Text.Trim()) > FeedbackClient.MaxContactLength;
            contactWarning.Visibility = contactTooLong ? Visibility.Visible : Visibility.Collapsed;
            if (!sent)
                dialog.IsPrimaryButtonEnabled = !sending && payload is not null && !tooLarge;
        }

        void SetSending(bool active)
        {
            sending = active;
            categoryHost.IsHitTestVisible = !active;
            messageBox.IsEnabled = !active;
            contactBox.IsEnabled = !active;
            diagToggle.IsEnabled = !active;
            statusRow.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
            dialog.PrimaryButtonText = T(active ? "보내는 중…" : "보내기");
            UpdateValidation();
        }

        void ShowSuccess()
        {
            sent = true;
            sending = false;
            var okIcon = new FontIcon
            {
                Glyph = "\uE73E",
                FontSize = 32,
                Foreground = Ui.Brush("AfterTakeWaveNowBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            var okLabel = Label(T("소중한 의견이 전달됐어요. 감사합니다!"), 15, true);
            okLabel.HorizontalTextAlignment = TextAlignment.Center;
            var card = StudioCard(Column(10, okIcon, okLabel), 28);
            card.MinWidth = 380;
            dialog.Content = card;
            dialog.PrimaryButtonText = T("확인");
            dialog.CloseButtonText = "";
            dialog.IsPrimaryButtonEnabled = true;
            dialog.DefaultButton = ContentDialogButton.Primary;
        }

        copyBtn.Click += (_, _) =>
        {
            string text = FeedbackClient.PublicCopyText(
                CategoryLabel(selected),
                UiText.Lines(messageBox.Text),
                diagToggle.IsChecked == true,
                diagPreview);
            if (TryCopyText(text)) copyBtn.Content = T("복사됨");
        };

        diagToggle.Checked += (_, _) => { diagLine.Visibility = Visibility.Visible; UpdateValidation(); };
        diagToggle.Unchecked += (_, _) => { diagLine.Visibility = Visibility.Collapsed; UpdateValidation(); };
        messageBox.TextChanged += (_, _) => UpdateValidation();
        contactBox.TextChanged += (_, _) => UpdateValidation();

        RefreshCategories();
        UpdateValidation();

        dialog.Closed += (_, _) =>
        {
            cts?.Cancel();
            cts?.Dispose();
            cts = null;
        };

        dialog.PrimaryButtonClick += async (_, args) =>
        {
            if (sent) return; // Allow normal close.
            args.Cancel = true;
            if (sending) return;
            var payload = FeedbackClient.CreatePayload(
                selected,
                UiText.Lines(messageBox.Text),
                contactBox.Text,
                diagToggle.IsChecked == true,
                locale: locale);
            if (payload is null)
            {
                UpdateValidation();
                return;
            }
            errorCard.Visibility = Visibility.Collapsed;
            copyBtn.Content = T("내용 복사");
            SetSending(true);
            cts?.Cancel();
            cts?.Dispose();
            cts = new CancellationTokenSource();
            var token = cts.Token;
            FeedbackSubmitResult result;
            try
            {
                result = await FeedbackClient.SubmitAsync(payload, ct: token);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            if (token.IsCancellationRequested || host.IsClosed) return;
            if (result.Status == FeedbackSubmitStatus.Sent)
            {
                ShowSuccess();
                return;
            }
            errorText.Text = result.Status switch
            {
                FeedbackSubmitStatus.PayloadTooLarge => T("내용이 너무 길어요. 글자 수를 조금 줄인 뒤 다시 보내 주세요."),
                FeedbackSubmitStatus.RateLimited => T("잠시 후 다시 시도해 주세요. (시간당 전송 횟수 초과)"),
                _ => T("전송하지 못했어요. 네트워크 연결을 확인하거나 내용을 복사해 GitHub Issues로 남겨 주세요. (복사 시 답변 이메일은 제외돼요)"),
            };
            errorCard.Visibility = Visibility.Visible;
            SetSending(false);
        };

        await host.ShowDialogAsync(dialog);
    }
}
