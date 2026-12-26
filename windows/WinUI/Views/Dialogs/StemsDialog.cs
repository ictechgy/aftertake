// StemsDialog.cs: 스템 분리 (on this computer) and 외부 스템 가져오기.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

/// <summary>The ways a song gets its stems. A local split asks which model, shows that model's weights and
/// dataset notice, and starts the engine only with the person's agreement to it; an import takes
/// files, a folder or a ZIP from a DAW or another tool, with what the person says about their terms.</summary>
internal sealed class StemsDialog
{
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private readonly EngineJobs _jobs;

    public StemsDialog(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
        _jobs = host.Jobs;
    }

    private sealed record Model(string? Id, string Name, string ModelTitle, string DatasetSummary, string CommercialSummary, string Notice, int Megabytes, (string Text, string Url)[] Links);

    private static readonly (string, string) KimCard = ("Kim 모델 카드", "https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"),
        KimData = ("Kim #3 데이터셋 공지", "https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"),
        ScnetLicence = ("SCNet #35 라이선스", "https://github.com/starrytong/SCNet/issues/35");

    private static readonly Model Vocals = new(null, "보컬 · 반주 분리", "Kim MelBand RoFormer",
        "MUSDB18·MoisesDB(비상업·연구용) 포함 약 1,400곡 학습",
        "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요.",
        "Kim MelBand RoFormer 가중치는 MIT지만 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔어요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 기존 스템은 보관해 두며, 상업 발매용으로는 DAW 등 무손실 외부 WAV 스템 가져오기도 쓸 수 있어요.",
        464, [KimCard, KimData]);

    private static readonly Model[] FourStems =
    [
        new("subroformer", "SubRoformer 48k (고품질 · 207 MB)", "SubRoformer 48k",
            "MUSDB18-HQ 100곡과 내부 500곡 포함 학습",
            "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요.",
            "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, MUSDB18-HQ 100곡과 내부 500곡이 학습 데이터에 포함되어 있어요. 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
            207, [("SubRoformer 카드", "https://huggingface.co/archimickey/SubRoformer"), ("체크포인트 · 라이선스 고지", "https://github.com/ArchiMickey/SubRoformer/blob/main/docs/checkpoints.md")]),
        new("scnet", "SCNet Base (빠름 · 13 MB)", "SCNet Base",
            "MUSDB18-HQ(교육·비상업 데이터셋)로만 학습",
            "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요.",
            "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었어요. 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
            13, [("SCNet Base 카드", "https://huggingface.co/audiojs/scnet"), ScnetLicence]),
        new("hybrid", "Kim + SCNet-large (하이브리드)", "Kim + SCNet-large",
            "MUSDB18·MoisesDB·MUSDB18-HQ(연구·비상업) 포함 학습",
            "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요.",
            "Kim + SCNet-large 하이브리드는 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있어요. 제3자 저장소(Hugging Face, 약 509 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
            509, [KimCard, KimData, ScnetLicence]),
    ];

    private static ComboBox Choice(string name, params string[] items)
    {
        var box = new ComboBox { ItemsSource = items, SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        AutomationProperties.SetName(box, name);
        return box;
    }

    public async Task SeparateAsync(string? initialMode = null, Action<long?, StemEstimateTarget, string>? onStarted = null)
    {
        var mode = Choice(T("분리 옵션"), T(Vocals.Name), T("4스템 분리"));
        if (string.Equals(initialMode, "4stems", StringComparison.OrdinalIgnoreCase)) mode.SelectedIndex = 1;
        var four = Choice(T("4스템 모델"), FourStems.Select(m => T(m.Name)).ToArray());
        var fourPart = Column(5, Label(T("4스템 모델"), 13, true), four);
        var quality = Choice(T("품질"), T("빠르게"), T("정밀하게"));
        double? duration = _host.State?["project"]?["duration"]?.GetValue<double>();

        var modelTitle = Label("", 13, true);
        var sizeBadgeText = Label("", 11, true, "AfterTakeSoftBrush");
        var cacheNote = Label("", 11.5, color: "AfterTakeSubBrush");
        var etaTitle = Label("", 12.5, true);
        var etaNote = Label("", 11.5, color: "AfterTakeSubBrush");
        var datasetSummary = Label("", 12.5);
        var commercialSummary = Label("", 12.5);
        var notice = Label("", 12, color: "AfterTakeSubBrush");
        var links = Row(14);
        var agree = new CheckBox { Content = Label(T("안내를 확인했고, 결과물의 이용 조건은 제가 확인할게요"), 13, true) };
        AutomationProperties.SetAutomationId(agree, "StemsConsent");

        FrameworkElement SummaryRow(string glyph, string heading, UIElement detail) =>
            Across(10,
                (new FontIcon { Glyph = glyph, FontSize = 14, Foreground = Ui.Brush("AfterTakeSubBrush"), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) }, 0),
                (Column(2, Label(T(heading), 11.5, true, "AfterTakeSubBrush"), detail), -1));

        var summaryCard = StudioCard(Column(10,
            SummaryRow("\uE950", "사용 모델", Column(2,
                Row(6, modelTitle, StudioWell(sizeBadgeText, 4)),
                cacheNote)),
            new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
            SummaryRow("\uE916", "예상 시간", Column(2, etaTitle, etaNote)),
            new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
            SummaryRow("\uE73E", "학습 데이터", datasetSummary),
            new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
            SummaryRow("\uE8D6", "상업 발매", commercialSummary)), 14);

        var detailExpander = new Expander
        {
            Header = Label(T("모델 출처 · 데이터셋 상세 고지"), 12.5, true),
            Content = Column(10, notice, links),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            IsExpanded = false,
        };

        // Splitting waits for the box: a button that did nothing without it would look broken.
        var dialog = new ContentDialog
        {
            Title = T("스템 분리"),
            Content = new ScrollViewer
            {
                MaxHeight = 560,
                Content = Column(12,
                    Column(5, Label(T("분리 옵션"), 13, true), mode),
                    fourPart,
                    Column(5, Label(T("품질"), 13, true), quality, Label(T("정밀하게는 곡을 더 촘촘히 겹쳐 나눠 경계가 매끄럽지만, 시간이 두 배쯤 걸려요"), 12, color: "AfterTakeSubBrush")),
                    summaryCard,
                    detailExpander,
                    agree),
            },
            PrimaryButtonText = T("동의하고 나누기"),
            SecondaryButtonText = T("이용 안내 · 고지"),
            CloseButtonText = T("취소"),
            IsPrimaryButtonEnabled = false,
        };
        agree.Checked += (_, _) => dialog.IsPrimaryButtonEnabled = true;
        agree.Unchecked += (_, _) => dialog.IsPrimaryButtonEnabled = false;

        Model Chosen() => mode.SelectedIndex == 1 ? FourStems[Math.Max(0, four.SelectedIndex)] : Vocals;
        StemEstimateTarget Target() => mode.SelectedIndex == 1
            ? StemEstimateTarget.LocalFour(Chosen().Id)
            : StemEstimateTarget.LocalVocals;

        void ShowNotice()
        {
            var model = Chosen();
            string q = quality.SelectedIndex == 1 ? "precise" : "fast";
            var est = StemTimeEstimator.Estimate(Target(), duration, q);
            // Agreed to for one model's terms, not for the next one's.
            agree.IsChecked = false;
            fourPart.Visibility = mode.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
            modelTitle.Text = model.ModelTitle;
            sizeBadgeText.Text = $"~{model.Megabytes} MB";
            cacheNote.Text = est.WeightsCached
                ? T("이 PC 캐시 폴더에 이미 준비되어 있어요")
                : T("처음 한 번만 내려받아요 (약 %lld MB). 저장 위치: %@", model.Megabytes, StemTimeEstimator.DisplayModelCacheRoot());
            etaTitle.Text = est.ConsentPrimaryText;
            etaNote.Text = est.WeightsCached
                ? T("모델이 이미 이 PC에 캐시되어 바로 시작해요")
                : T("최초 1회 모델 다운로드(%@) 시간은 네트워크에 따라 추가돼요", $"~{model.Megabytes} MB");
            datasetSummary.Text = T(model.DatasetSummary);
            commercialSummary.Text = T(model.CommercialSummary);
            notice.Text = T(model.Notice);
            links.Children.Clear();
            foreach (var (text, url) in model.Links)
                links.Children.Add(new HyperlinkButton { Content = T(text), NavigateUri = new Uri(url), Padding = new Thickness(0) });
        }
        mode.SelectionChanged += (_, _) => ShowNotice();
        four.SelectionChanged += (_, _) => ShowNotice();
        quality.SelectionChanged += (_, _) => ShowNotice();
        ShowNotice();

        ContentDialogResult answer;
        while ((answer = await _host.ShowDialogAsync(dialog)) == ContentDialogResult.Secondary) await NoticesDialog.ShowAsync(_host);
        if (answer != ContentDialogResult.Primary || agree.IsChecked != true) return;
        await _host.Safe(async () =>
        {
            string kind = mode.SelectedIndex == 1 ? "4stems" : "vocals", how = quality.SelectedIndex == 1 ? "precise" : "fast";
            var target = Target();
            JsonObject job = Chosen().Id is string model
                ? _core.Command(new { type = "SeparateLocalStems", mode = kind, quality = how, model, accept_research_weights = true })
                : _core.Command(new { type = "SeparateLocalStems", mode = kind, quality = how, accept_research_weights = true });
            if (EngineJobs.JobOf(job) is not long jobId) return;
            _jobs.Begin(T("로컬에서 스템 나누는 중…"));
            _jobs.Track(jobId);
            _host.TrackStemsJob(jobId, target, how);
            onStarted?.Invoke(jobId, target, how);
            await _host.RefreshStateAsync();
        });
    }

    public async Task ImportAsync(Action<long>? onStarted = null)
    {
        var picked = new List<string>();
        var selected = Label(T("선택한 파일·폴더가 없어요"), 13, color: "AfterTakeSubBrush");
        var locked = new CheckBox { Content = T("무손실 샘플 동기화 WAV로 검증"), IsChecked = true };
        var tool = new TextBox { PlaceholderText = T("예: Logic Pro, Moises, LALAL.AI") };
        AutomationProperties.SetName(tool, T("분리 도구 / DAW (선택)"));
        var terms = new TextBox { PlaceholderText = "https://…" };
        AutomationProperties.SetName(terms, T("이용 약관 URL (선택)"));
        var cleared = new CheckBox { Content = T("상업 사용 조건이 확인된 외부 스템으로 표시") };
        var dialog = new ContentDialog
        {
            Title = T("외부 스템 가져오기"),
            PrimaryButtonText = T("가져오기"),
            CloseButtonText = T("취소"),
            IsPrimaryButtonEnabled = false,
        };

        void Pick(IReadOnlyList<string> paths)
        {
            if (paths.Count == 0) return;
            picked.Clear();
            picked.AddRange(paths);
            dialog.IsPrimaryButtonEnabled = true;
            selected.Text = T("선택한 항목 %lld개", picked.Count) + "\n" + string.Join("\n", picked.Select(Path.GetFileName).Take(4)) + (picked.Count > 4 ? "\n…" : "");
        }
        var files = OutlineButton(T("파일 고르기…"));
        files.Click += async (_, _) =>
        {
            var picker = new FileOpenPicker();
            foreach (string type in DropPlan.AudioTypes.Append(".zip").Concat(DropPlan.MidiTypes)) picker.FileTypeFilter.Add(type);
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            Pick((await picker.PickMultipleFilesAsync()).Select(f => f.Path).ToArray());
        };
        var folder = OutlineButton(T("폴더 선택"));
        folder.Click += async (_, _) =>
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            if (await picker.PickSingleFolderAsync() is { } found) Pick([found.Path]);
        };

        dialog.Content = new ScrollViewer
        {
            MaxHeight = 520,
            Content = Column(12,
                Label(T("DAW나 상용 스템 분리 도구에서 내보낸 스템 파일·폴더 또는 Suno ZIP을 지금 곡에 가져와요. 함께 있는 MIDI 파일(.mid)도 자동으로 가져와요."), color: "AfterTakeSubBrush"),
                Row(8, files, folder), selected, locked,
                Label(T("무손실 WAV 스템이 원곡과 샘플 단위로 합산되면 로컬 ML 가중치 없이도 음정/박자 수정과 직접 다시 부르기를 바로 쓸 수 있어요."), 12, color: "AfterTakeSubBrush"),
                Column(5, Label(T("분리 도구 / DAW (선택)")), tool), Column(5, Label(T("이용 약관 URL (선택)")), terms), cleared),
        };
        if (await _host.ShowDialogAsync(dialog) != ContentDialogResult.Primary || picked.Count == 0) return;
        await _host.Safe(async () =>
        {
            JsonObject job = _core.ImportStems(
                picked,
                tool: string.IsNullOrWhiteSpace(tool.Text) ? null : tool.Text.Trim(),
                termsUrl: string.IsNullOrWhiteSpace(terms.Text) ? null : terms.Text.Trim(),
                commercialCleared: cleared.IsChecked == true,
                sampleLocked: locked.IsChecked == true);
            if (EngineJobs.JobOf(job) is not long jobId) return;
            _jobs.Begin(T("외부 스템 가져오는 중…"));
            _jobs.Track(jobId);
            _host.TrackStemsJob(jobId, null, "fast");
            onStarted?.Invoke(jobId);
            await _host.RefreshStateAsync();
        });
    }

    public async Task CustomRunnersAsync(Action<long?, StemEstimateTarget, string, IReadOnlyList<string>?>? onStarted = null)
    {
        var runners = new List<JsonObject>();
        string? currentId = null;
        bool updatingList = false;
        bool registryBroken = false;
        bool canResetRegistry = false;
        string? brokenSha256 = null;
        string runnersPath = StemRunnerRecovery.ResolvePath();
        ContentDialog? dialog = null;

        var selector = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
        AutomationProperties.SetName(selector, T("등록된 러너"));
        var deleteBtn = OutlineButton(T("삭제"));
        deleteBtn.IsEnabled = false;
        var selectorRow = Across(8, (selector, -1), (deleteBtn, 0));

        var registryErrorDetail = Label("", 11.5, color: "AfterTakeSubBrush");
        var registryPathLabel = Label(runnersPath, 11, color: "AfterTakeSubBrush");
        var openFolderBtn = OutlineButton(T("폴더 열기"));
        var backupResetBtn = OutlineButton(T("백업 후 초기화"));
        var retryReadBtn = OutlineButton(T("다시 읽기"));
        var registryErrorCard = StudioCard(Column(8,
            Label(T("외부 스템 러너 설정 파일(stem_runners.json)을 읽지 못했어요. 손상된 파일은 백업해 두고 새 목록으로 시작하거나 폴더를 열어 직접 확인해 주세요."),
                12, true, "AfterTakeAccentTextBrush"),
            registryPathLabel,
            registryErrorDetail,
            Row(8, backupResetBtn, openFolderBtn, retryReadBtn)), 12);
        registryErrorCard.Visibility = Visibility.Collapsed;

        TextBox Field(string name, string hint)
        {
            var box = new TextBox { PlaceholderText = hint };
            AutomationProperties.SetName(box, name);
            return box;
        }
        var nameBox = Field(T("이름"), T("예: audio-separator RoFormer"));
        var exeBox = Field(T("실행 파일 / 명령"), T("예: audio-separator, demucs, python3"));
        var browseBtn = OutlineButton(T("찾아보기…"));
        var exeRow = Across(8, (exeBox, -1), (browseBtn, 0));

        var argsBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.NoWrap,
            MinHeight = 96,
        };
        string argsLabel = T("인자 목록 (한 줄에 하나 · {input}, {output_dir} 필수 · {sample_rate}, {channels} 선택)");
        AutomationProperties.SetName(argsBox, argsLabel);
        var sampleLockModes = new[] { "auto", "require", "off" };
        var sampleLockBox = Choice(T("무손실 샘플 동기화 검증"),
            T("자동 감지 (auto: 무손실 합산 일치 시 검증)"), T("무손실 샘플 일치 필수 (require)"), T("검증 끄기 (off: 정렬만 확인)"));
        var termsBox = Field(T("이용 약관 URL (선택)"), "https://…");
        const int LeastSeconds = 10, MostSeconds = 7200;
        string timeoutLabel = T("제한 시간 (초, %lld~%lld)", LeastSeconds, MostSeconds);
        var timeoutBox = Field(timeoutLabel, "1800");
        timeoutBox.Text = "1800";
        var clearedCheck = new CheckBox { Content = T("상업 사용 조건이 직접 확인된 러너로 표시") };
        var statusText = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeAccentTextBrush"),
            Visibility = Visibility.Collapsed,
        };

        void ClearFields()
        {
            currentId = null;
            nameBox.Text = "";
            exeBox.Text = "";
            argsBox.Text = "--output_dir\n{output_dir}\n{input}";
            sampleLockBox.SelectedIndex = 0;
            termsBox.Text = "";
            timeoutBox.Text = "1800";
            clearedCheck.IsChecked = false;
            deleteBtn.IsEnabled = false;
        }

        void LoadRunnerIntoFields(JsonObject r)
        {
            currentId = r["id"]?.GetValue<string>();
            nameBox.Text = r["name"]?.GetValue<string>() ?? "";
            exeBox.Text = r["executable"]?.GetValue<string>() ?? "";
            var argLines = (r["args"] as JsonArray)?.Select(n => n?.GetValue<string>() ?? "") ?? Array.Empty<string>();
            argsBox.Text = string.Join("\n", argLines);
            string sl = (r["sample_locked"]?.GetValue<string>() ?? "auto").ToLowerInvariant();
            int slIdx = Array.IndexOf(sampleLockModes, sl);
            sampleLockBox.SelectedIndex = slIdx >= 0 ? slIdx : 0;
            termsBox.Text = r["terms_url"]?.GetValue<string>() ?? "";
            long timeoutVal = r["timeout_seconds"]?.GetValue<long>() ?? 1800;
            timeoutBox.Text = timeoutVal.ToString(System.Globalization.CultureInfo.InvariantCulture);
            clearedCheck.IsChecked = r["commercial_cleared"]?.GetValue<bool>() == true;
            deleteBtn.IsEnabled = !string.IsNullOrEmpty(currentId);
        }

        void SyncRegistryUi()
        {
            selector.IsEnabled = !registryBroken;
            deleteBtn.IsEnabled = !registryBroken && !string.IsNullOrEmpty(currentId);
            if (dialog is not null)
            {
                dialog.IsPrimaryButtonEnabled = !registryBroken;
                dialog.IsSecondaryButtonEnabled = !registryBroken;
            }
        }

        void ReloadRunners(string? selectId = null)
        {
            updatingList = true;
            try
            {
                runners.Clear();
                JsonObject reply = _core.ListStemRunners();
                if (reply["path"]?.GetValue<string>() is { Length: > 0 } p)
                {
                    runnersPath = p;
                    registryPathLabel.Text = p;
                }
                if (reply["runners"] is JsonArray arr)
                {
                    foreach (JsonNode? node in arr)
                    {
                        if (node is JsonObject obj) runners.Add(obj);
                    }
                }
                registryBroken = false;
                canResetRegistry = false;
                brokenSha256 = null;
                backupResetBtn.Visibility = Visibility.Collapsed;
                backupResetBtn.IsEnabled = false;
                registryErrorCard.Visibility = Visibility.Collapsed;
                var labels = new List<string> { T("새 러너…") };
                foreach (var r in runners)
                {
                    string name = r["name"]?.GetValue<string>() ?? r["id"]?.GetValue<string>() ?? "—";
                    string id = r["id"]?.GetValue<string>() ?? "";
                    labels.Add(string.IsNullOrEmpty(id) ? name : $"{name} ({id})");
                }
                selector.ItemsSource = labels;
                int idx = 0;
                if (!string.IsNullOrEmpty(selectId))
                {
                    int found = runners.FindIndex(r => r["id"]?.GetValue<string>() == selectId);
                    if (found >= 0) idx = found + 1;
                }
                selector.SelectedIndex = idx;
                if (idx > 0) LoadRunnerIntoFields(runners[idx - 1]);
                else ClearFields();
            }
            catch (CoreException ex)
            {
                registryBroken = true;
                canResetRegistry = ex.Code is "decode" or "invalid_argument";
                brokenSha256 = canResetRegistry ? StemRunnerRecovery.TryHashFile(runnersPath) : null;
                backupResetBtn.Visibility = canResetRegistry ? Visibility.Visible : Visibility.Collapsed;
                backupResetBtn.IsEnabled = canResetRegistry && brokenSha256 is not null;
                runners.Clear();
                selector.ItemsSource = new List<string> { T("새 러너…") };
                selector.SelectedIndex = 0;
                ClearFields();
                registryErrorDetail.Text = ex.Code switch
                {
                    "decode" => T("JSON 형식이 손상되어 외부 스템 러너 목록을 읽지 못했어요."),
                    "unsupported_schema_version" => T("더 새 버전의 앱에서 만든 외부 스템 러너 설정 파일이에요. 앱을 업데이트한 뒤 다시 열어 주세요."),
                    "invalid_argument" => T("외부 스템 러너 설정 항목이 올바르지 않아 목록을 읽지 못했어요."),
                    _ => EngineJobs.ErrorMessage(ex),
                };
                registryErrorCard.Visibility = Visibility.Visible;
            }
            finally
            {
                updatingList = false;
                SyncRegistryUi();
            }
        }

        openFolderBtn.Click += (_, _) =>
        {
            try
            {
                string? dir = Path.GetDirectoryName(runnersPath);
                if (!string.IsNullOrWhiteSpace(dir) && Directory.Exists(dir))
                    System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(dir) { UseShellExecute = true });
            }
            catch (Exception ex)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = EngineJobs.ErrorMessage(ex);
                statusText.Visibility = Visibility.Visible;
            }
        };
        backupResetBtn.Click += (_, _) =>
        {
            if (!canResetRegistry) return;
            try
            {
                JsonObject res = _core.ResetStemRunners(brokenSha256);
                string backup = res["backup"]?.GetValue<string>() ?? "";
                ReloadRunners(null);
                if (!registryBroken)
                {
                    statusText.Foreground = Ui.Brush("AfterTakeSubBrush");
                    statusText.Text = T("손상된 설정 파일을 백업하고 새 목록을 준비했어요: %@", Path.GetFileName(backup));
                    statusText.Visibility = Visibility.Visible;
                }
            }
            catch (CoreException ex) when (ex.Code == "invalid_argument")
            {
                ReloadRunners(null);
                if (!registryBroken)
                {
                    statusText.Foreground = Ui.Brush("AfterTakeSubBrush");
                    statusText.Text = T("외부 스템 러너 설정 파일이 이미 복구되어 현재 목록을 불러왔어요.");
                }
                else
                {
                    statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                    statusText.Text = registryErrorDetail.Text;
                }
                statusText.Visibility = Visibility.Visible;
            }
            catch (Exception ex)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = EngineJobs.ErrorMessage(ex);
                statusText.Visibility = Visibility.Visible;
            }
        };
        retryReadBtn.Click += (_, _) =>
        {
            statusText.Visibility = Visibility.Collapsed;
            ReloadRunners(null);
        };

        selector.SelectionChanged += (_, _) =>
        {
            if (updatingList) return;
            statusText.Visibility = Visibility.Collapsed;
            int idx = selector.SelectedIndex;
            if (idx > 0 && idx - 1 < runners.Count) LoadRunnerIntoFields(runners[idx - 1]);
            else ClearFields();
        };

        deleteBtn.Click += (_, _) =>
        {
            if (registryBroken || string.IsNullOrEmpty(currentId)) return;
            try
            {
                _core.DeleteStemRunner(currentId);
                statusText.Visibility = Visibility.Collapsed;
                ReloadRunners(null);
            }
            catch (Exception ex)
            {
                statusText.Text = RunnerSays(ex, termsBox.Text.Trim());
                statusText.Visibility = Visibility.Visible;
            }
        };

        browseBtn.Click += async (_, _) =>
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            var file = await picker.PickSingleFileAsync();
            if (file is not null) exeBox.Text = file.Path;
        };

        void ApplyPreset(string name, string exe, string[] args, string sl = "auto", string termsUrl = "")
        {
            currentId = null;
            updatingList = true;
            try { selector.SelectedIndex = 0; }
            finally { updatingList = false; }
            deleteBtn.IsEnabled = false;
            nameBox.Text = name;
            exeBox.Text = exe;
            argsBox.Text = string.Join("\n", args);
            int slIdx = Array.IndexOf(sampleLockModes, sl);
            sampleLockBox.SelectedIndex = slIdx >= 0 ? slIdx : 0;
            termsBox.Text = termsUrl;
            timeoutBox.Text = "1800";
            clearedCheck.IsChecked = false;
            statusText.Visibility = Visibility.Collapsed;
        }

        var pSep = OutlineButton("audio-separator");
        pSep.MinHeight = 32; pSep.MinWidth = 110;
        pSep.Click += (_, _) => ApplyPreset("audio-separator", "audio-separator", new[] { "--output_format", "WAV", "--output_dir", "{output_dir}", "{input}" });
        var pDemucs = OutlineButton("Demucs CLI");
        pDemucs.MinHeight = 32; pDemucs.MinWidth = 110;
        pDemucs.Click += (_, _) => ApplyPreset("Demucs CLI", "demucs", new[] { "-o", "{output_dir}", "{input}" });
        var pPy = OutlineButton(T("Python 스크립트"));
        pPy.MinHeight = 32; pPy.MinWidth = 110;
        pPy.Click += (_, _) => ApplyPreset(T("Python 스크립트"), "python", new[] { @"C:\path\to\my_split.py", "{input}", "{output_dir}" });
        var pDeformer = OutlineButton(T("DeFormer CLI (비상업)"));
        pDeformer.MinHeight = 32; pDeformer.MinWidth = 140;
        pDeformer.Click += (_, _) => ApplyPreset(
            T("DeFormer CLI (비상업)"),
            "pixi",
            new[] { "run", "--manifest-path", @"C:\path\to\DeFormer\pixi.toml", "separate", "--ckpt", @"C:\path\to\deformer_m.pt", "{input}", "-o", "{output_dir}" },
            "auto",
            "https://huggingface.co/facebook/DeFormer"
        );
        ToolTipService.SetToolTip(pDeformer, T("facebookresearch/DeFormer 12스템 외부 CLI (CC BY-NC 4.0 비상업·연구용). 체크포인트(.pt) 경로를 본인 환경에 맞게 바꿔 쓰세요"));
        var presetRow = Column(6, Row(6, pSep, pDemucs, pPy), Row(6, pDeformer));

        string? SaveCurrent(bool showSavedNote)
        {
            if (registryBroken) return null;
            if (!int.TryParse(timeoutBox.Text.Trim(), System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out int timeoutSeconds)
                || timeoutSeconds is < LeastSeconds or > MostSeconds)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = T("제한 시간은 %lld~%lld초 사이의 정수여야 해요.", LeastSeconds, MostSeconds);
                statusText.Visibility = Visibility.Visible;
                return null;
            }
            var argArray = new JsonArray();
            foreach (string rawLine in Typed(argsBox).Split('\n'))
            {
                string line = rawLine.Trim();
                if (!string.IsNullOrEmpty(line)) argArray.Add(line);
            }
            var payload = new JsonObject
            {
                ["name"] = nameBox.Text.Trim(),
                ["executable"] = exeBox.Text.Trim(),
                ["args"] = argArray,
                ["sample_locked"] = sampleLockModes[Math.Clamp(sampleLockBox.SelectedIndex, 0, sampleLockModes.Length - 1)],
                ["terms_url"] = termsBox.Text.Trim(),
                ["commercial_cleared"] = clearedCheck.IsChecked == true,
                ["timeout_seconds"] = timeoutSeconds,
            };
            if (!string.IsNullOrEmpty(currentId)) payload["id"] = currentId;

            try
            {
                JsonObject saved = _core.SaveStemRunner(payload)["runner"]!.AsObject();
                string? savedId = saved["id"]?.GetValue<string>();
                ReloadRunners(savedId);
                if (showSavedNote)
                {
                    statusText.Foreground = Ui.Brush("AfterTakeSubBrush");
                    statusText.Text = T("저장했어요: %@", savedId);
                    statusText.Visibility = Visibility.Visible;
                }
                else
                {
                    statusText.Visibility = Visibility.Collapsed;
                }
                return savedId;
            }
            catch (Exception ex)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = RunnerSays(ex, termsBox.Text.Trim());
                statusText.Visibility = Visibility.Visible;
                return null;
            }
        }

        ReloadRunners(null);

        dialog = new ContentDialog
        {
            Title = T("외부 스템 러너"),
            Content = new ScrollViewer
            {
                MaxHeight = 560,
                Content = Column(12,
                    registryErrorCard,
                    Label(T("audio-separator·Demucs·사용자 Python 스크립트 같은 로컬 스템 분리 CLI를 등록하고 실행해요"), color: "AfterTakeSubBrush"),
                    Label(T("셸 없이 인자를 그대로 넘겨 실행해요. 외부 도구와 모델의 라이선스는 직접 확인해 주세요."), 12, color: "AfterTakeSubBrush"),
                    Part(T("등록된 러너"), selectorRow), Part(T("템플릿 채우기"), presetRow), Part(T("이름"), nameBox),
                    Part(T("실행 파일 / 명령"), exeRow), Part(argsLabel, argsBox), Part(T("무손실 샘플 동기화 검증"), sampleLockBox),
                    Part(T("이용 약관 URL (선택)"), termsBox), Part(timeoutLabel, timeoutBox), clearedCheck, statusText),
            },
            PrimaryButtonText = T("저장 후 실행"),
            SecondaryButtonText = T("저장"),
            CloseButtonText = T("닫기"),
        };
        SyncRegistryUi();
        static StackPanel Part(string name, UIElement control) => Column(5, Label(name), control);

        string? runId = null;
        dialog.SecondaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (!registryBroken) SaveCurrent(showSavedNote: true);
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (registryBroken)
            {
                args.Cancel = true;
                return;
            }
            string? savedId = SaveCurrent(showSavedNote: false);
            if (string.IsNullOrEmpty(savedId))
            {
                args.Cancel = true;
                return;
            }
            runId = savedId;
        };

        if (await _host.ShowDialogAsync(dialog) != ContentDialogResult.Primary || string.IsNullOrEmpty(runId)) return;
        await _host.Safe(async () =>
        {
            string[] runnerArgs = Typed(argsBox).Split('\n').Select(s => s.Trim()).Where(s => s.Length > 0).ToArray();
            var target = StemEstimateTarget.FromCustomRunner(runId, nameBox.Text.Trim(), exeBox.Text.Trim(), runnerArgs);
            JsonObject job = _core.RunCustomStemRunner(runId);
            if (EngineJobs.JobOf(job) is not long jobId) return;
            _jobs.Begin(T("커스텀 러너 실행 중: %@", nameBox.Text.Trim()));
            _jobs.Track(jobId);
            _host.TrackStemsJob(jobId, target, "fast", runnerArgs);
            onStarted?.Invoke(jobId, target, "fast", runnerArgs);
            await _host.RefreshStateAsync();
        });
    }

    /// <summary>What is wrong with a runner, in the catalogue's words: the core names the field that it refused.</summary>
    private static string RunnerSays(Exception e, string url)
    {
        bool Names(string field) => e.Message.Contains("runner." + field, StringComparison.Ordinal);
        return Names("name") ? T("러너 이름은 1~80자의 한 줄 텍스트여야 해요.")
            : Names("executable") ? T("실행 파일 경로 또는 명령을 입력해 주세요.")
            : Names("args items") ? T("실행 인자에 사용할 수 없는 문자가 있어요.")
            : Names("args") ? T("실행 인자에는 {input}과 {output_dir} 자리표시자가 모두 포함되어야 해요.")
            : Names("terms_url") ? T("이용 약관 URL은 http:// 또는 https://로 시작해야 해요: %@", url)
            : EngineJobs.ErrorMessage(e);
    }
}
