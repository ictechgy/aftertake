// ManagedRunnerController.cs: manages listing, installing, cancelling, uninstalling, and registering
// managed external stem runners through AfterTakeCoreClient + EngineJobs without disturbing the song footer.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Nodes;
using AfterTake.Core;
using static AfterTake.Core.Strings;

namespace AfterTake;

internal sealed class ManagedRunnerController
{
    private readonly Func<AfterTakeCoreClient> _getCore;
    private readonly Func<EngineJobs> _getJobs;
    private readonly Action<bool, bool, string, string?> _onInstallFinished;

    private int _listGeneration;
    private long? _installJobId;
    private bool _installCancelled;

    public IReadOnlyList<ManagedStemRunnerStatus> Runners { get; private set; } = Array.Empty<ManagedStemRunnerStatus>();
    public bool Loading { get; private set; }
    public string? InstallingRunnerId { get; private set; }
    public string InstallDetail { get; private set; } = "";
    public string? UninstallingRunnerId { get; private set; }
    public string? ErrorMessage { get; private set; }
    public string? StatusNotice { get; private set; }
    public bool IsBusy => InstallingRunnerId is not null || UninstallingRunnerId is not null;

    /// <summary>Raised when state changes; <c>true</c> means only <see cref="InstallDetail"/> updated.</summary>
    public event Action<bool>? Changed;

    public ManagedRunnerController(
        Func<AfterTakeCoreClient> getCore,
        Func<EngineJobs> getJobs,
        Action<bool, bool, string, string?> onInstallFinished)
    {
        _getCore = getCore;
        _getJobs = getJobs;
        _onInstallFinished = onInstallFinished;
    }

    public void Refresh()
    {
        int generation = ++_listGeneration;
        Loading = true;
        Changed?.Invoke(false);
        try
        {
            JsonObject reply = _getCore().Command(new
            {
                type = "RunEngine",
                args = ManagedRunnerLogic.BuildListArgs(),
                timeout_seconds = 30.0,
            });
            if (EngineJobs.JobOf(reply) is not long jobId)
            {
                Loading = false;
                if (InstallingRunnerId is null)
                    ErrorMessage = EngineJobs.ErrorMessage("engine_spawn");
                Changed?.Invoke(false);
                return;
            }
            _getJobs().SubscribeJob(jobId, null, ev =>
            {
                if (generation != _listGeneration) return;
                Loading = false;
                bool ok = ev["ok"]?.GetValue<bool>() == true;
                if (ok)
                {
                    try
                    {
                        Runners = ManagedRunnerLogic.ParseRunnerList(ev["stdout"]?.GetValue<string>() ?? "");
                    }
                    catch (Exception ex)
                    {
                        Runners = Array.Empty<ManagedStemRunnerStatus>();
                        if (InstallingRunnerId is null)
                            ErrorMessage = EngineJobs.ErrorMessage(ex);
                    }
                }
                else
                {
                    Runners = Array.Empty<ManagedStemRunnerStatus>();
                    if (InstallingRunnerId is null)
                        ErrorMessage = EngineJobs.Says(ev);
                }
                Changed?.Invoke(false);
            });
        }
        catch (Exception ex)
        {
            if (generation != _listGeneration) return;
            Loading = false;
            Runners = Array.Empty<ManagedStemRunnerStatus>();
            if (InstallingRunnerId is null)
                ErrorMessage = EngineJobs.ErrorMessage(ex);
            Changed?.Invoke(false);
        }
    }

    public void Install(ManagedStemRunnerStatus runner, bool acceptNonCommercial)
    {
        if (IsBusy) return;
        string[] args;
        try
        {
            args = ManagedRunnerLogic.BuildInstallArgs(runner, acceptNonCommercial);
        }
        catch (InvalidOperationException ex)
        {
            ErrorMessage = ex.Message;
            StatusNotice = null;
            Changed?.Invoke(false);
            return;
        }

        InstallingRunnerId = runner.Id;
        InstallDetail = T("설치 준비 중…");
        ErrorMessage = null;
        StatusNotice = null;
        _installCancelled = false;
        _installJobId = null;
        Changed?.Invoke(false);

        try
        {
            JsonObject reply = _getCore().Command(new
            {
                type = "RunEngine",
                args,
                timeout_seconds = 3600.0,
            });
            if (EngineJobs.JobOf(reply) is not long jobId)
            {
                InstallingRunnerId = null;
                InstallDetail = "";
                ErrorMessage = EngineJobs.ErrorMessage("engine_spawn");
                _onInstallFinished(false, false, runner.Name, ErrorMessage);
                Changed?.Invoke(false);
                return;
            }
            _installJobId = jobId;
            _getJobs().SubscribeJob(
                jobId,
                line =>
                {
                    if (_installCancelled || InstallingRunnerId != runner.Id) return;
                    if (string.IsNullOrWhiteSpace(line) || ManagedRunnerLogic.IsLibraryWarningLine(line)) return;
                    string clean = line.Trim();
                    if (clean.StartsWith("✗ ", StringComparison.Ordinal))
                        clean = clean[2..].Trim();
                    if (clean.Length == 0 || clean == InstallDetail) return;
                    InstallDetail = clean;
                    Changed?.Invoke(true);
                },
                ev =>
                {
                    bool wasCancelled = _installCancelled
                        || string.Equals(ev["error"]?["code"]?.GetValue<string>(), "engine_cancelled", StringComparison.Ordinal);
                    bool ok = ev["ok"]?.GetValue<bool>() == true;
                    _installJobId = null;
                    InstallingRunnerId = null;
                    InstallDetail = "";
                    _installCancelled = false;

                    if (wasCancelled)
                    {
                        StatusNotice = T("외부 러너 설치를 취소했어요");
                    }
                    else if (ok)
                    {
                        ErrorMessage = null;
                        StatusNotice = T("외부 러너 설치 완료: %@", runner.Name);
                    }
                    else
                    {
                        StatusNotice = null;
                        string msg = EngineJobs.Says(ev);
                        ErrorMessage = string.IsNullOrWhiteSpace(msg) ? T("외부 러너를 설치하지 못했어요") : msg;
                    }
                    _onInstallFinished(ok, wasCancelled, runner.Name, ErrorMessage);
                    Refresh();
                    Changed?.Invoke(false);
                });
        }
        catch (Exception ex)
        {
            _installJobId = null;
            InstallingRunnerId = null;
            InstallDetail = "";
            _installCancelled = false;
            ErrorMessage = EngineJobs.ErrorMessage(ex);
            StatusNotice = null;
            _onInstallFinished(false, false, runner.Name, ErrorMessage);
            Changed?.Invoke(false);
        }
    }

    public void CancelInstall()
    {
        if (_installJobId is not long jobId || InstallingRunnerId is null) return;
        _installCancelled = true;
        InstallDetail = T("취소하는 중…");
        Changed?.Invoke(true);
        try
        {
            _getJobs().CancelJob(jobId);
        }
        catch (Exception ex)
        {
            ErrorMessage = EngineJobs.ErrorMessage(ex);
            Changed?.Invoke(false);
        }
    }

    public void Uninstall(ManagedStemRunnerStatus runner)
    {
        if (IsBusy) return;
        bool wasPartial = runner.Partial && !runner.Installed;
        UninstallingRunnerId = runner.Id;
        ErrorMessage = null;
        StatusNotice = null;
        Changed?.Invoke(false);

        try
        {
            JsonObject reply = _getCore().Command(new
            {
                type = "RunEngine",
                args = ManagedRunnerLogic.BuildUninstallArgs(runner.Id),
                timeout_seconds = 120.0,
            });
            if (EngineJobs.JobOf(reply) is not long jobId)
            {
                UninstallingRunnerId = null;
                ErrorMessage = EngineJobs.ErrorMessage("engine_spawn");
                Changed?.Invoke(false);
                return;
            }
            _getJobs().SubscribeJob(jobId, null, ev =>
            {
                UninstallingRunnerId = null;
                bool ok = ev["ok"]?.GetValue<bool>() == true;
                if (ok)
                {
                    ErrorMessage = null;
                    StatusNotice = wasPartial
                        ? T("남은 설치 파일을 정리했어요: %@", runner.Name)
                        : T("외부 러너를 제거했어요: %@", runner.Name);
                }
                else
                {
                    StatusNotice = null;
                    ErrorMessage = EngineJobs.Says(ev);
                }
                Refresh();
                Changed?.Invoke(false);
            });
        }
        catch (Exception ex)
        {
            UninstallingRunnerId = null;
            ErrorMessage = EngineJobs.ErrorMessage(ex);
            StatusNotice = null;
            Changed?.Invoke(false);
        }
    }

    public bool RegisterDetectedSystemRunner(
        ManagedStemRunnerStatus runner,
        IReadOnlyList<JsonObject> existingRunners,
        bool consented)
    {
        if (string.IsNullOrWhiteSpace(runner.SystemExecutable)) return false;
        if (runner.IsRestricted && !consented)
        {
            ErrorMessage = T("연구·비상업 전용 가중치를 쓰는 러너예요. 안내에 동의한 뒤 등록할 수 있어요.");
            StatusNotice = null;
            Changed?.Invoke(false);
            return false;
        }
        if (runner.KindIsDeFormer && string.IsNullOrWhiteSpace(runner.CheckpointPath))
        {
            ErrorMessage = T("체크포인트 파일 경로를 ‘고급 · 직접 설정’ 탭에서 지정해 주세요.");
            StatusNotice = null;
            Changed?.Invoke(false);
            return false;
        }

        string newId = ManagedRunnerLogic.PickSystemRunnerId(
            runner.Id,
            existingRunners.Select(r => r["id"]?.GetValue<string>() ?? "").Where(s => s.Length > 0));
        var args = new JsonArray();
        foreach (string arg in runner.DefaultArgs)
            args.Add(arg);
        var payload = new JsonObject
        {
            ["id"] = newId,
            ["name"] = runner.Name,
            ["executable"] = runner.SystemExecutable,
            ["args"] = args,
            ["sample_locked"] = runner.SampleLocked,
            ["terms_url"] = runner.TermsUrl,
            ["commercial_cleared"] = false,
            ["timeout_seconds"] = runner.KindIsDeFormer ? 7200 : 1800,
        };
        try
        {
            _getCore().SaveStemRunner(payload);
            ErrorMessage = null;
            StatusNotice = T("시스템 러너를 등록했어요: %@", runner.Name);
            Refresh();
            Changed?.Invoke(false);
            return true;
        }
        catch (Exception ex)
        {
            StatusNotice = null;
            ErrorMessage = EngineJobs.ErrorMessage(ex);
            Changed?.Invoke(false);
            return false;
        }
    }

    public void ClearNotice()
    {
        ErrorMessage = null;
        StatusNotice = null;
    }

    public void OnSessionRenewed()
    {
        _listGeneration++;
        Loading = false;
        Runners = Array.Empty<ManagedStemRunnerStatus>();
    }
}
