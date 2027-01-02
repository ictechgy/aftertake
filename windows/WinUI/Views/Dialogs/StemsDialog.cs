// StemsDialog.cs: 스템 분리 (on this computer) and 외부 스템 가져오기.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Text;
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

    private enum RunnerDialogMode
    {
        Catalog,
        ConsentInstall,
        ConfirmUninstall,
        ConfirmSystemRegister,
    }

    private sealed record RunnerPresentation(
        string Title,
        string? Variant,
        string Capability,
        string License,
        bool Restricted,
        string Headline,
        string? Footnote);

    private static RunnerPresentation PresentationFor(ManagedStemRunnerStatus runner) => runner.Id switch
    {
        "deformer-m" => new(
            "DeFormer-M", T("12스템 · 고품질"), T("최대 10레인"), T("비상업 CC-BY-NC-4.0"), true,
            T("드럼·베이스·보컬·기타·건반·관악·현악 등 12개 악기로 세밀하게 분리해요."),
            T("리테이크·음정 편집 미지원 · 상업 발매 불가")),
        "deformer-s" => new(
            "DeFormer-S", T("12스템 · 경량"), T("최대 10레인"), T("비상업 CC-BY-NC-4.0"), true,
            T("DeFormer의 빠른 경량 모델(46M)이에요. DeFormer-M과 가상환경을 함께 써요."),
            T("리테이크·음정 편집 미지원 · 상업 발매 불가")),
        "audio-separator" => new(
            "audio-separator", T("다중 모델 CLI"), "RoFormer · MDX", T("코드 MIT"), false,
            T("RoFormer·MDX 등 다양한 분리 체크포인트를 골라 실행하는 오픈소스 CLI예요."),
            T("모델별 가중치 라이선스 개별 확인")),
        "demucs-cli" => new(
            "Demucs CLI", T("4·6스템 (htdemucs)"), T("4 · 6스템"), T("연구 전용 #327"), true,
            T("PyTorch 기반 공식 Demucs CLI로 4스템·6스템 분리를 실행해요."),
            T("코드는 MIT이나 기본 가중치(#327, MUSDB18)는 연구·비상업 전용 · 상업 발매 불가")),
        "stem-fission-small" => new(
            "Stem Fission v1-Small", T("4스템"), T("샘플 일치 필수"), "MIT", false,
            T("보컬·드럼·베이스·그 밖 4개로 나눠요. 합이 원곡과 샘플 단위로 맞을 때만 가져와요."),
            T("코드·가중치 MIT(Meta, PupuM2D 고지 포함) · 학습 음원 미확인 · Meta 공식 제품 아님")),
        "stem-fission-large-vocals" => new(
            "Stem Fission v1-Large", T("2스템 · 보컬 전용"), T("샘플 일치 필수"), "MIT", false,
            T("큰 모델로 보컬만 뽑고, 원곡에서 보컬을 뺀 나머지를 반주로 만들어요. CPU에서는 오래 걸려요."),
            T("코드·가중치 MIT(Meta, PupuM2D 고지 포함) · 학습 음원 미확인 · Meta 공식 제품 아님")),
        _ => new(
            runner.Name,
            null,
            runner.StemsLabel,
            runner.CodeLicense.Contains("NC", StringComparison.OrdinalIgnoreCase)
                ? T("비상업 %@", runner.CodeLicense)
                : (runner.IsRestricted ? T("연구 전용") : runner.CodeLicense),
            runner.IsRestricted,
            runner.Summary,
            null),
    };

    private static string FormatSizeGb(int approxSizeMb) =>
        (approxSizeMb / 1000.0).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture);

    private static string[] PresetArgsFor(ManagedStemRunnerStatus runner)
    {
        if (runner.KindIsDeFormer)
        {
            string ckpt = string.Equals(runner.Id, "deformer-s", StringComparison.OrdinalIgnoreCase)
                ? @"C:\path\to\deformer_s.pt"
                : @"C:\path\to\deformer_m.pt";
            return ["--ckpt", ckpt, "--format", "wav", "{input}", "-o", "{output_dir}"];
        }
        return runner.DefaultArgs.Count > 0 ? runner.DefaultArgs.ToArray() : ["--output_dir", "{output_dir}", "{input}"];
    }

    public async Task CustomRunnersAsync(Action<long?, StemEstimateTarget, string, IReadOnlyList<string>?>? onStarted = null)
    {
        var controller = _host.ManagedRunners;
        var runners = new List<JsonObject>();
        string? currentId = null;
        int activeTab = 0;
        var mode = RunnerDialogMode.Catalog;
        ManagedStemRunnerStatus? pendingRunner = null;
        bool updatingList = false;
        bool registryBroken = false;
        bool canResetRegistry = false;
        bool ranFromCard = false;
        bool wasControllerBusy = controller.IsBusy;
        string? brokenSha256 = null;
        string? runId = null;
        string runName = "";
        string runExe = "";
        string[] runArgs = [];
        string runnersPath = StemRunnerRecovery.ResolvePath();
        double? duration = _host.State?["project"]?["duration"]?.GetValue<double>();
        ContentDialog? dialog = null;
        TextBlock? activeInstallDetailText = null;
        string? activeInstallDetailRunnerId = null;

        var easyTabBtn = QuietButton(T("간편 설치"));
        var advTabBtn = QuietButton(T("고급 · 직접 설정"));
        foreach (var tb in new[] { easyTabBtn, advTabBtn })
        {
            tb.MinHeight = 25;
            tb.Padding = new Thickness(10, 2, 10, 3);
            tb.CornerRadius = Ui.Radius("AfterTakeRadiusCell");
        }
        var tabBar = StudioWell(Row(2, easyTabBtn, advTabBtn), 3);
        var headerRow = Across(10,
            (Label(T("추가 분리 도구를 격리 폴더에 간편 설치하거나 직접 등록해 실행해요."), 12, color: "AfterTakeSubBrush"), -1),
            (tabBar, 0));

        var easyCardsPanel = Column(10);
        var easyStatusText = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed,
        };
        var easyView = Column(10, easyCardsPanel, easyStatusText);
        var confirmView = Column(12);
        confirmView.Visibility = Visibility.Collapsed;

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
            if (dialog is null) return;
            if (mode == RunnerDialogMode.ConsentInstall && pendingRunner is { } installTarget)
            {
                dialog.Title = installTarget.NonCommercialOnly ? T("비상업·연구 전용 외부 러너 설치") : T("외부 러너 설치");
                dialog.PrimaryButtonText = ManagedRunnerLogic.InstallButtonTitle(installTarget);
                dialog.SecondaryButtonText = T("취소");
                dialog.CloseButtonText = "";
                dialog.IsPrimaryButtonEnabled = true;
                dialog.IsSecondaryButtonEnabled = true;
                dialog.DefaultButton = ContentDialogButton.Primary;
                return;
            }
            if (mode == RunnerDialogMode.ConfirmUninstall && pendingRunner is { } removeTarget)
            {
                dialog.Title = removeTarget.Installed ? T("외부 러너 제거") : T("남은 설치 파일 정리");
                dialog.PrimaryButtonText = removeTarget.Installed ? T("제거") : T("정리");
                dialog.SecondaryButtonText = T("취소");
                dialog.CloseButtonText = "";
                dialog.IsPrimaryButtonEnabled = true;
                dialog.IsSecondaryButtonEnabled = true;
                dialog.DefaultButton = ContentDialogButton.Secondary;
                return;
            }
            if (mode == RunnerDialogMode.ConfirmSystemRegister && pendingRunner is { } sysTarget)
            {
                dialog.Title = T("연구·비상업 전용 러너 등록: %@", sysTarget.Name);
                dialog.PrimaryButtonText = T("동의하고 등록");
                dialog.SecondaryButtonText = T("취소");
                dialog.CloseButtonText = "";
                dialog.IsPrimaryButtonEnabled = true;
                dialog.IsSecondaryButtonEnabled = true;
                dialog.DefaultButton = ContentDialogButton.Secondary;
                return;
            }

            dialog.Title = T("외부 스템 러너");
            dialog.CloseButtonText = T("닫기");
            dialog.DefaultButton = ContentDialogButton.Close;
            if (activeTab == 0)
            {
                dialog.PrimaryButtonText = "";
                dialog.SecondaryButtonText = T("새로고침");
                dialog.IsPrimaryButtonEnabled = false;
                dialog.IsSecondaryButtonEnabled = !controller.Loading && !controller.IsBusy;
            }
            else
            {
                dialog.PrimaryButtonText = T("저장 후 실행");
                dialog.SecondaryButtonText = T("저장");
                dialog.IsPrimaryButtonEnabled = !registryBroken;
                dialog.IsSecondaryButtonEnabled = !registryBroken;
            }
        }

        Action<int>? switchTab = null;
        Action<string, string, string[], string, string, string>? applyPresetFn = null;
        Action<string?, bool>? reloadFn = null;
        var advancedView = Column(12);

        void SyncVisibility()
        {
            bool inCatalog = mode == RunnerDialogMode.Catalog;
            headerRow.Visibility = inCatalog ? Visibility.Visible : Visibility.Collapsed;
            confirmView.Visibility = inCatalog ? Visibility.Collapsed : Visibility.Visible;
            registryErrorCard.Visibility = inCatalog && registryBroken ? Visibility.Visible : Visibility.Collapsed;
            easyView.Visibility = inCatalog && activeTab == 0 ? Visibility.Visible : Visibility.Collapsed;
            advancedView.Visibility = inCatalog && activeTab == 1 ? Visibility.Visible : Visibility.Collapsed;
            statusText.Visibility = inCatalog && activeTab == 1 && !string.IsNullOrEmpty(statusText.Text) ? Visibility.Visible : Visibility.Collapsed;
        }

        void SetTab(int idx)
        {
            activeTab = idx == 1 ? 1 : 0;
            easyTabBtn.Background = Ui.Brush(activeTab == 0 ? "AfterTakeSegOnBrush" : "AfterTakeClearBrush");
            easyTabBtn.Foreground = Ui.Brush(activeTab == 0 ? "AfterTakeInkBrush" : "AfterTakeSubBrush");
            easyTabBtn.FontWeight = activeTab == 0 ? FontWeights.SemiBold : FontWeights.Normal;
            advTabBtn.Background = Ui.Brush(activeTab == 1 ? "AfterTakeSegOnBrush" : "AfterTakeClearBrush");
            advTabBtn.Foreground = Ui.Brush(activeTab == 1 ? "AfterTakeInkBrush" : "AfterTakeSubBrush");
            advTabBtn.FontWeight = activeTab == 1 ? FontWeights.SemiBold : FontWeights.Normal;
            SyncVisibility();
            SyncRegistryUi();
        }
        switchTab = SetTab;
        easyTabBtn.Click += (_, _) => SetTab(0);
        advTabBtn.Click += (_, _) => SetTab(1);

        void OpenDetectedInAdvanced(ManagedStemRunnerStatus runner)
        {
            string[] args = PresetArgsFor(runner);
            applyPresetFn?.Invoke(
                runner.Name,
                runner.SystemExecutable ?? runner.Entrypoint,
                args,
                runner.SampleLocked,
                runner.TermsUrl,
                runner.KindIsDeFormer ? "7200" : "1800");
            mode = RunnerDialogMode.Catalog;
            pendingRunner = null;
            SetTab(1);
        }

        void BuildConfirmView()
        {
            confirmView.Children.Clear();
            if (pendingRunner is not { } target) return;
            var p = PresentationFor(target);
            if (mode == RunnerDialogMode.ConsentInstall)
            {
                string sizeGb = FormatSizeGb(target.ApproxSizeMb);
                var headerIcon = new Border
                {
                    Width = 36,
                    Height = 36,
                    CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
                    Background = Ui.Brush("AfterTakeLaneBrush"),
                    BorderBrush = Ui.Brush(target.IsRestricted ? "AfterTakeCautionBrush" : "AfterTakeHairlineBrush"),
                    BorderThickness = new Thickness(1),
                    Child = new FontIcon
                    {
                        Glyph = target.IsRestricted ? "\uE7BA" : "\uE896",
                        FontSize = 16,
                        Foreground = Ui.Brush(target.IsRestricted ? "AfterTakeCautionBrush" : "AfterTakeInkBrush"),
                    },
                };
                confirmView.Children.Add(Across(12,
                    (headerIcon, 0),
                    (Column(4,
                        Row(8, PillBadge(p.License, accent: target.IsRestricted), PillBadge(T("약 %@", $"{sizeGb} GB"))),
                        Label(target.Name, 12.5, color: "AfterTakeSubBrush")), -1)));

                FrameworkElement DetailRow(string glyph, string label, UIElement detail, string tint = "AfterTakeSubBrush") =>
                    Across(10,
                        (new FontIcon { Glyph = glyph, FontSize = 13, Foreground = Ui.Brush(tint), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) }, 0),
                        (Column(3, Label(label, 11.5, true, "AfterTakeSubBrush"), detail), -1));

                var pathLabel = Label(ManagedRunnerLogic.DisplayRunnersRoot(), 11.5);
                pathLabel.FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas");

                var licenseBody = Column(3,
                    Label(T("코드: %@ · 가중치: %@", target.CodeLicense, target.WeightsLicense), 12.5, true),
                    Label(
                        target.NonCommercialOnly
                            ? T("비상업·연구 전용 조건이라 상업 발매곡에는 쓸 수 없으며, 결과 스템은 항상 연구용으로 표시돼요.")
                            : T("결과물의 이용 조건 확인 책임은 사용자에게 있습니다."),
                        11.5,
                        color: target.NonCommercialOnly ? "AfterTakeAccentTextBrush" : "AfterTakeSubBrush"));

                confirmView.Children.Add(StudioCard(Column(10,
                    DetailRow("\uE7B8", T("설치 대상"), Column(2,
                        Row(6, Label(p.Title, 13, true), PillBadge(T("약 %@", $"{sizeGb} GB"))),
                        Label(T("공식 출처에서 격리 환경과 모델 파일을 내려받아요."), 11.5, color: "AfterTakeSubBrush"))),
                    new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
                    DetailRow("\uE8B7", T("설치 경로"), pathLabel),
                    new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
                    DetailRow(target.NonCommercialOnly ? "\uE7BA" : "\uE73E", T("라이선스 조건"), licenseBody,
                        target.NonCommercialOnly ? "AfterTakeCautionBrush" : "AfterTakeSubBrush")), 14));

                if (Uri.TryCreate(target.TermsUrl, UriKind.Absolute, out Uri? termsUri))
                {
                    confirmView.Children.Add(new HyperlinkButton
                    {
                        Content = T("약관·출처 열기"),
                        NavigateUri = termsUri,
                        Padding = new Thickness(0),
                    });
                }
            }
            else if (mode == RunnerDialogMode.ConfirmUninstall)
            {
                string body = target.Installed
                    ? T("‘%@’의 격리 환경·체크포인트와 AfterTake가 만든 등록 정보를 지울까요? 직접 등록하거나 고친 러너 설정과 이미 가져온 곡 스템은 그대로 남아요.", target.Name)
                    : T("‘%@’ 설치가 끝나지 않아 남은 파일(격리 환경·체크포인트·임시 파일)을 지울까요? 직접 등록한 러너 설정은 그대로 남아요.", target.Name);
                confirmView.Children.Add(StudioCard(Label(body, 12.5), 14));
            }
            else if (mode == RunnerDialogMode.ConfirmSystemRegister)
            {
                string sysExe = target.SystemExecutable ?? target.Entrypoint;
                string body = T(
                    "이 PC에서 찾은 %1$@를 등록해요. 코드 라이선스는 %2$@이지만 모델 가중치(%3$@)는 연구·비상업 목적 전용이라 상업 발매곡에 쓸 수 없고, 결과 스템은 항상 연구용으로 표시돼요.",
                    sysExe, target.CodeLicense, target.WeightsLicense);
                var openAdvBtn = OutlineButton(T("고급 설정에서 열기"), () => OpenDetectedInAdvanced(target));
                confirmView.Children.Add(StudioCard(Column(10, Label(body, 12.5), openAdvBtn), 14));
            }
        }

        void EnterMode(RunnerDialogMode nextMode, ManagedStemRunnerStatus? target)
        {
            mode = nextMode;
            pendingRunner = target;
            if (nextMode != RunnerDialogMode.Catalog)
                BuildConfirmView();
            SyncVisibility();
            SyncRegistryUi();
        }

        void RunFromCard(JsonObject reg)
        {
            string? id = reg["id"]?.GetValue<string>();
            if (string.IsNullOrWhiteSpace(id) || !_host.HasProject || _host.IsBusy || registryBroken) return;
            runId = id;
            runName = reg["name"]?.GetValue<string>() ?? id;
            runExe = reg["executable"]?.GetValue<string>() ?? "";
            runArgs = (reg["args"] as JsonArray)?.Select(n => n?.GetValue<string>() ?? "").Where(s => s.Length > 0).ToArray() ?? [];
            ranFromCard = true;
            dialog?.Hide();
        }

        void EditFromCard(JsonObject reg)
        {
            string? id = reg["id"]?.GetValue<string>();
            int found = runners.FindIndex(r => r["id"]?.GetValue<string>() == id);
            updatingList = true;
            try
            {
                if (found >= 0)
                {
                    selector.SelectedIndex = found + 1;
                    LoadRunnerIntoFields(runners[found]);
                }
            }
            finally
            {
                updatingList = false;
            }
            statusText.Text = "";
            statusText.Visibility = Visibility.Collapsed;
            switchTab?.Invoke(1);
        }

        void DeleteFromCard(JsonObject reg)
        {
            string? id = reg["id"]?.GetValue<string>();
            if (registryBroken || string.IsNullOrEmpty(id)) return;
            try
            {
                _core.DeleteStemRunner(id);
                statusText.Text = "";
                statusText.Visibility = Visibility.Collapsed;
                reloadFn?.Invoke(null, false);
            }
            catch (Exception ex)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = RunnerSays(ex, reg["terms_url"]?.GetValue<string>() ?? "");
                statusText.Visibility = Visibility.Visible;
            }
        }

        void SyncEasyStatusBanner()
        {
            if (!string.IsNullOrWhiteSpace(controller.ErrorMessage))
            {
                easyStatusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                easyStatusText.Text = controller.ErrorMessage;
                easyStatusText.Visibility = Visibility.Visible;
            }
            else if (!string.IsNullOrWhiteSpace(controller.StatusNotice))
            {
                easyStatusText.Foreground = Ui.Brush("AfterTakeSubBrush");
                easyStatusText.Text = controller.StatusNotice;
                easyStatusText.Visibility = Visibility.Visible;
            }
            else
            {
                easyStatusText.Text = "";
                easyStatusText.Visibility = Visibility.Collapsed;
            }
        }

        void RebuildEasyCards()
        {
            easyCardsPanel.Children.Clear();
            activeInstallDetailText = null;
            activeInstallDetailRunnerId = null;

            var infoLines = Column(6,
                Across(8,
                    (new FontIcon { Glyph = "\uE8B7", FontSize = 13, Foreground = Ui.Brush("AfterTakeSubBrush"), VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) }, 0),
                    (Label(T("공식 출처에서 격리 폴더(%@)에 설치되며 언제든 제거할 수 있어요.", ManagedRunnerLogic.DisplayRunnersRoot()), 12, color: "AfterTakeSubBrush"), -1)));
            if (!ManagedRunnerLogic.AllowNonCommercialInstall())
            {
                infoLines.Children.Add(Label(
                    T("이 빌드에서는 비상업·연구 전용 외부 러너(DeFormer, Demucs CLI) 설치가 비활성화되어 있어요."),
                    11.5, color: "AfterTakeAccentTextBrush"));
            }
            easyCardsPanel.Children.Add(StudioWell(infoLines, 10));

            if (controller.Loading && controller.Runners.Count == 0)
            {
                var ring = new ProgressRing { IsActive = true, Width = 16, Height = 16 };
                easyCardsPanel.Children.Add(new Border
                {
                    Padding = new Thickness(0, 18, 0, 18),
                    Child = Row(8, ring, Label(T("설치 가능한 외부 러너 목록을 불러오는 중…"), 12.5, color: "AfterTakeSubBrush")),
                    HorizontalAlignment = HorizontalAlignment.Center,
                });
            }
            else if (controller.Runners.Count == 0)
            {
                easyCardsPanel.Children.Add(StudioCard(Column(6,
                    Label(T("러너 목록을 불러오지 못했어요."), 13, true),
                    Label(T("엔진 상태를 확인한 뒤 ‘새로고침’을 누르거나, ‘고급 · 직접 설정’ 탭에서 수동으로 등록해 주세요."), 12, color: "AfterTakeSubBrush")), 14));
            }

            var matchedIds = new HashSet<string>(StringComparer.Ordinal);
            foreach (ManagedStemRunnerStatus runner in controller.Runners)
            {
                var p = PresentationFor(runner);
                bool isInstalling = string.Equals(controller.InstallingRunnerId, runner.Id, StringComparison.Ordinal);
                bool isUninstalling = string.Equals(controller.UninstallingRunnerId, runner.Id, StringComparison.Ordinal);
                bool otherBusy = controller.IsBusy && !isInstalling && !isUninstalling;
                JsonObject? reg = ManagedRunnerLogic.ManagedRegistration(runner, runners);
                if (reg?["id"]?.GetValue<string>() is { Length: > 0 } regId)
                    matchedIds.Add(regId);

                string[] estArgs = reg is not null
                    ? ((reg["args"] as JsonArray)?.Select(n => n?.GetValue<string>() ?? "").ToArray() ?? runner.DefaultArgs.ToArray())
                    : runner.DefaultArgs.ToArray();
                bool isManaged = reg is null
                    ? true
                    : StemTimeEstimator.IsManagedRunnerExecutable(reg["executable"]?.GetValue<string>());
                bool availCuda = string.Equals(runner.AvailableAccelerator, "cuda", StringComparison.OrdinalIgnoreCase);
                bool useCuda = !StemTimeEstimator.ExplicitCpuDeviceArg(estArgs)
                    && (runner.UsesCuda || (!runner.Installed && availCuda));
                var estimate = StemTimeEstimator.Estimate(
                    StemEstimateTarget.FromCustomRunner(runner.Id, runner.Name, runner.Executable ?? runner.Entrypoint, estArgs),
                    duration, "fast", estArgs, isManagedRunner: isManaged, useCudaGpu: useCuda);

                var headerBadges = Row(6);
                if (runner.UsesCuda || (!runner.Installed && availCuda))
                    headerBadges.Children.Add(PillBadge("NVIDIA CUDA"));
                if (!string.IsNullOrEmpty(p.Capability))
                    headerBadges.Children.Add(PillBadge(p.Capability));
                headerBadges.Children.Add(PillBadge(p.License, accent: p.Restricted));

                var titleRow = Row(6, Label(p.Title, 14, true));
                if (!string.IsNullOrEmpty(p.Variant))
                    titleRow.Children.Add(Label(p.Variant, 12, color: "AfterTakeSubBrush"));
                var cardHeader = Across(8, (titleRow, -1), (headerBadges, 0));

                var cardBody = Column(4, Label(p.Headline, 12.5));
                if (!string.IsNullOrEmpty(p.Footnote))
                    cardBody.Children.Add(Label(p.Footnote, 11.5, color: "AfterTakeSubBrush"));
                if (runner.CanUpgradeToCuda)
                    cardBody.Children.Add(Label(
                        string.IsNullOrWhiteSpace(runner.GpuName)
                            ? T("NVIDIA GPU가 감지되었어요. 재설치하면 CUDA 가속을 쓸 수 있어요.")
                            : T("NVIDIA GPU(%@)가 감지되었어요. 재설치하면 CUDA 가속을 쓸 수 있어요.", runner.GpuName),
                        11.5, color: "AfterTakeSubBrush"));
                cardBody.Children.Add(Row(5,
                    new FontIcon { Glyph = "\uE916", FontSize = 11, Foreground = Ui.Brush("AfterTakeSubBrush") },
                    Label(estimate.RunnerCardText, 11.5, color: "AfterTakeSubBrush")));
                if (reg is not null)
                {
                    int regTimeout = (int)(reg["timeout_seconds"]?.GetValue<long>() ?? 1800);
                    if (estimate.ExceedsTimeoutWarning(regTimeout) is { } timeoutWarn)
                        cardBody.Children.Add(Label(timeoutWarn, 11.5, color: "AfterTakeAccentTextBrush"));
                }

                FrameworkElement footer;
                if (isInstalling)
                {
                    var detailText = new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(controller.InstallDetail) ? T("설치 중…") : controller.InstallDetail,
                        FontSize = 11.5,
                        FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
                        Foreground = Ui.Brush("AfterTakeSubBrush"),
                        TextTrimming = TextTrimming.CharacterEllipsis,
                        VerticalAlignment = VerticalAlignment.Center,
                    };
                    activeInstallDetailText = detailText;
                    activeInstallDetailRunnerId = runner.Id;
                    var cancelBtn = OutlineButton(T("취소"), controller.CancelInstall);
                    footer = Across(8,
                        (new ProgressRing { IsActive = true, Width = 14, Height = 14, VerticalAlignment = VerticalAlignment.Center }, 0),
                        (detailText, -1),
                        (cancelBtn, 0));
                }
                else if (isUninstalling)
                {
                    string removeMsg = runner.Partial && !runner.Installed
                        ? T("남은 설치 파일을 정리하는 중…")
                        : T("외부 러너를 제거하는 중…");
                    footer = Row(8,
                        new ProgressRing { IsActive = true, Width = 14, Height = 14, VerticalAlignment = VerticalAlignment.Center },
                        Label(removeMsg, 11.5, color: "AfterTakeSubBrush"));
                }
                else if (runner.Partial && !runner.Installed)
                {
                    var captured = runner;
                    var cleanBtn = OutlineButton(T("잔여 파일 정리…"), () => EnterMode(RunnerDialogMode.ConfirmUninstall, captured));
                    cleanBtn.IsEnabled = !otherBusy;
                    var repairBtn = PrimaryButton(T("복구·재설치…"), () => EnterMode(RunnerDialogMode.ConsentInstall, captured));
                    repairBtn.MinHeight = 30;
                    repairBtn.IsEnabled = !otherBusy;
                    footer = Across(8,
                        (Across(6,
                            (new FontIcon { Glyph = "\uE7BA", FontSize = 12, Foreground = Ui.Brush("AfterTakeAccentTextBrush") }, 0),
                            (Label(T("설치가 끝나지 않았거나 일부 파일이 손상됐어요."), 11.5, color: "AfterTakeAccentTextBrush"), -1)), -1),
                        (Row(6, cleanBtn, repairBtn), 0));
                }
                else
                {
                    var statusLeft = Row(6);
                    if (runner.Installed)
                    {
                        string badge = runner.InstalledSizeMb > 0
                            ? T("설치됨 · %lld MB", runner.InstalledSizeMb)
                            : T("설치됨");
                        statusLeft.Children.Add(PillBadge(badge));
                    }
                    else if (!string.IsNullOrEmpty(runner.SystemExecutable))
                    {
                        statusLeft.Children.Add(PillBadge(T("시스템에 있음")));
                    }
                    else
                    {
                        statusLeft.Children.Add(PillBadge(T("미설치")));
                    }
                    if (!runner.Installed)
                        statusLeft.Children.Add(Label(T("약 %@ GB", FormatSizeGb(runner.ApproxSizeMb)), 11.5, color: "AfterTakeSubBrush"));
                    if (Uri.TryCreate(runner.SourceUrl, UriKind.Absolute, out Uri? sourceUri))
                    {
                        statusLeft.Children.Add(new HyperlinkButton
                        {
                            Content = T("공식 저장소 ↗"),
                            NavigateUri = sourceUri,
                            Padding = new Thickness(4, 0, 4, 0),
                            FontSize = 11.5,
                            VerticalAlignment = VerticalAlignment.Center,
                        });
                    }

                    var actionRight = Row(6);
                    var capturedRunner = runner;
                    if (runner.Installed && reg is not null)
                    {
                        var capturedReg = reg;
                        if (runner.CanUpgradeToCuda)
                        {
                            var upgradeBtn = OutlineButton(T("CUDA 재설치…"), () => EnterMode(RunnerDialogMode.ConsentInstall, capturedRunner));
                            upgradeBtn.IsEnabled = !otherBusy;
                            actionRight.Children.Add(upgradeBtn);
                        }
                        var removeBtn = OutlineButton(T("제거…"), () => EnterMode(RunnerDialogMode.ConfirmUninstall, capturedRunner));
                        removeBtn.IsEnabled = !otherBusy;
                        var editBtn = OutlineButton(T("설정 편집"), () => EditFromCard(capturedReg));
                        editBtn.IsEnabled = !registryBroken;
                        var runBtn = PrimaryButton(T("바로 실행"), () => RunFromCard(capturedReg));
                        runBtn.MinHeight = 30;
                        runBtn.IsEnabled = _host.HasProject && !_host.IsBusy && !registryBroken && !otherBusy;
                        actionRight.Children.Add(removeBtn);
                        actionRight.Children.Add(editBtn);
                        actionRight.Children.Add(runBtn);
                    }
                    else
                    {
                        if (!string.IsNullOrEmpty(runner.SystemExecutable))
                        {
                            var sysBtn = OutlineButton(ManagedRunnerLogic.SystemRunnerButtonTitle(runner), () =>
                            {
                                switch (ManagedRunnerLogic.RouteForSystemRunner(capturedRunner))
                                {
                                    case SystemRunnerRoute.Advanced:
                                        OpenDetectedInAdvanced(capturedRunner);
                                        break;
                                    case SystemRunnerRoute.Consent:
                                        EnterMode(RunnerDialogMode.ConfirmSystemRegister, capturedRunner);
                                        break;
                                    case SystemRunnerRoute.Register:
                                        if (controller.RegisterDetectedSystemRunner(capturedRunner, consented: false))
                                            reloadFn?.Invoke(null, false);
                                        break;
                                }
                            });
                            sysBtn.IsEnabled = !otherBusy && !registryBroken;
                            ToolTipService.SetToolTip(sysBtn, runner.SystemExecutable);
                            actionRight.Children.Add(sysBtn);
                        }
                        if (runner.Installed)
                        {
                            if (runner.CanUpgradeToCuda)
                        {
                            var upgradeBtn = OutlineButton(T("CUDA 재설치…"), () => EnterMode(RunnerDialogMode.ConsentInstall, capturedRunner));
                            upgradeBtn.IsEnabled = !otherBusy;
                            actionRight.Children.Add(upgradeBtn);
                        }
                        var removeBtn = OutlineButton(T("제거…"), () => EnterMode(RunnerDialogMode.ConfirmUninstall, capturedRunner));
                            removeBtn.IsEnabled = !otherBusy;
                            actionRight.Children.Add(removeBtn);
                        }
                        var installBtn = OutlineButton(T("설치…"), () => EnterMode(RunnerDialogMode.ConsentInstall, capturedRunner));
                        installBtn.IsEnabled = !otherBusy;
                        actionRight.Children.Add(installBtn);
                    }
                    footer = Across(8, (statusLeft, -1), (actionRight, 0));
                }

                easyCardsPanel.Children.Add(StudioCard(Column(8,
                    cardHeader,
                    cardBody,
                    new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
                    footer), 14));
            }

            var extras = runners.Where(r => r["id"]?.GetValue<string>() is { Length: > 0 } rid && !matchedIds.Contains(rid)).ToArray();
            if (extras.Length > 0)
            {
                easyCardsPanel.Children.Add(Label(T("직접 등록한 러너"), 12.5, true, "AfterTakeSubBrush"));
                foreach (JsonObject extra in extras)
                {
                    var captured = extra;
                    string rname = extra["name"]?.GetValue<string>() ?? extra["id"]?.GetValue<string>() ?? "—";
                    string rexe = extra["executable"]?.GetValue<string>() ?? "";
                    var delBtn = OutlineButton(T("삭제"), () => DeleteFromCard(captured));
                    delBtn.IsEnabled = !registryBroken;
                    var editBtn = OutlineButton(T("설정 편집"), () => EditFromCard(captured));
                    editBtn.IsEnabled = !registryBroken;
                    var runBtn = PrimaryButton(T("바로 실행"), () => RunFromCard(captured));
                    runBtn.MinHeight = 30;
                    runBtn.IsEnabled = _host.HasProject && !_host.IsBusy && !registryBroken;
                    easyCardsPanel.Children.Add(StudioCard(Across(8,
                        (Column(2, Label(rname, 13.5, true), Label(rexe, 11.5, color: "AfterTakeSubBrush")), -1),
                        (Row(6, delBtn, editBtn, runBtn), 0)), 12));
                }
            }
            SyncEasyStatusBanner();
        }

        void ReloadRunners(string? selectId = null, bool preserveForm = false)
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
                if (preserveForm)
                {
                    if (idx == 0)
                        currentId = null;
                    deleteBtn.IsEnabled = !string.IsNullOrEmpty(currentId);
                }
                else if (idx > 0) LoadRunnerIntoFields(runners[idx - 1]);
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
                RebuildEasyCards();
                SyncVisibility();
                SyncRegistryUi();
            }
        }
        reloadFn = ReloadRunners;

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

        void ApplyPreset(string name, string exe, string[] args, string sl = "auto", string termsUrl = "", string timeout = "1800")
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
            timeoutBox.Text = timeout;
            clearedCheck.IsChecked = false;
            statusText.Visibility = Visibility.Collapsed;
        }
        applyPresetFn = ApplyPreset;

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

        advancedView.Children.Add(Label(T("audio-separator·Demucs·사용자 Python 스크립트 같은 로컬 스템 분리 CLI를 등록하고 실행해요"), color: "AfterTakeSubBrush"));
        advancedView.Children.Add(Label(T("셸 없이 인자를 그대로 넘겨 실행해요. 외부 도구와 모델의 라이선스는 직접 확인해 주세요."), 12, color: "AfterTakeSubBrush"));
        advancedView.Children.Add(Part(T("등록된 러너"), selectorRow));
        advancedView.Children.Add(Part(T("템플릿 채우기"), presetRow));
        advancedView.Children.Add(Part(T("이름"), nameBox));
        advancedView.Children.Add(Part(T("실행 파일 / 명령"), exeRow));
        advancedView.Children.Add(Part(argsLabel, argsBox));
        advancedView.Children.Add(Part(T("무손실 샘플 동기화 검증"), sampleLockBox));
        advancedView.Children.Add(Part(T("이용 약관 URL (선택)"), termsBox));
        advancedView.Children.Add(Part(timeoutLabel, timeoutBox));
        advancedView.Children.Add(clearedCheck);

        ReloadRunners(null);

        dialog = new ContentDialog
        {
            Title = T("외부 스템 러너"),
            Content = Column(12,
                headerRow,
                new ScrollViewer
                {
                    MaxHeight = 520,
                    Content = Column(12,
                        registryErrorCard,
                        easyView,
                        advancedView,
                        confirmView,
                        statusText),
                }),
            CloseButtonText = T("닫기"),
        };
        SetTab(0);
        static StackPanel Part(string name, UIElement control) => Column(5, Label(name), control);

        void OnControllerChanged(bool detailOnly)
        {
            if (detailOnly
                && mode == RunnerDialogMode.Catalog
                && activeTab == 0
                && activeInstallDetailText is not null
                && string.Equals(activeInstallDetailRunnerId, controller.InstallingRunnerId, StringComparison.Ordinal))
            {
                activeInstallDetailText.Text = string.IsNullOrWhiteSpace(controller.InstallDetail)
                    ? T("설치 중…")
                    : controller.InstallDetail;
                return;
            }
            bool nowBusy = controller.IsBusy;
            if (wasControllerBusy && !nowBusy)
            {
                wasControllerBusy = false;
                ReloadRunners(currentId, preserveForm: activeTab == 1);
            }
            else
            {
                wasControllerBusy = nowBusy;
                RebuildEasyCards();
                SyncRegistryUi();
            }
        }

        controller.ClearNotice();
        controller.Changed += OnControllerChanged;
        controller.Refresh();

        dialog.SecondaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            if (mode != RunnerDialogMode.Catalog)
            {
                EnterMode(RunnerDialogMode.Catalog, null);
                return;
            }
            if (activeTab == 0)
            {
                if (!controller.Loading && !controller.IsBusy)
                {
                    controller.ClearNotice();
                    ReloadRunners(null);
                    controller.Refresh();
                }
                return;
            }
            if (!registryBroken && activeTab == 1) SaveCurrent(showSavedNote: true);
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (mode == RunnerDialogMode.ConsentInstall && pendingRunner is { } toInstall)
            {
                args.Cancel = true;
                EnterMode(RunnerDialogMode.Catalog, null);
                controller.Install(toInstall, acceptNonCommercial: toInstall.NonCommercialOnly);
                return;
            }
            if (mode == RunnerDialogMode.ConfirmUninstall && pendingRunner is { } toUninstall)
            {
                args.Cancel = true;
                EnterMode(RunnerDialogMode.Catalog, null);
                controller.Uninstall(toUninstall);
                return;
            }
            if (mode == RunnerDialogMode.ConfirmSystemRegister && pendingRunner is { } toRegister)
            {
                args.Cancel = true;
                EnterMode(RunnerDialogMode.Catalog, null);
                if (controller.RegisterDetectedSystemRunner(toRegister, consented: true))
                    ReloadRunners(null, preserveForm: activeTab == 1);
                return;
            }
            if (registryBroken || activeTab != 1)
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
            runName = nameBox.Text.Trim();
            runExe = exeBox.Text.Trim();
            runArgs = Typed(argsBox).Split('\n').Select(s => s.Trim()).Where(s => s.Length > 0).ToArray();
        };

        ContentDialogResult dlgRes;
        try
        {
            dlgRes = await _host.ShowDialogAsync(dialog);
        }
        finally
        {
            controller.Changed -= OnControllerChanged;
        }
        if ((!ranFromCard && dlgRes != ContentDialogResult.Primary) || string.IsNullOrEmpty(runId)) return;
        await _host.Safe(async () =>
        {
            var target = StemEstimateTarget.FromCustomRunner(runId, runName, runExe, runArgs);
            bool isManaged = StemTimeEstimator.IsManagedRunnerExecutable(runExe);
            bool useCudaGpu = StemTimeEstimator.EffectiveCudaGpu(runExe, runArgs, controller.Runners);
            JsonObject job = _core.RunCustomStemRunner(runId);
            if (EngineJobs.JobOf(job) is not long jobId) return;
            _jobs.Begin(T("커스텀 러너 실행 중: %@", runName));
            _jobs.Track(jobId);
            _host.TrackStemsJob(jobId, target, "fast", runArgs, useCudaGpu, isManaged);
            onStarted?.Invoke(jobId, target, "fast", runArgs);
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
