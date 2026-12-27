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
        try
        {
            if (_getJobs().CancelJob(jobId))
            {
                _installCancelled = true;
                InstallDetail = T("취소하는 중…");
                Changed?.Invoke(true);
            }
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

    public bool RegisterDetectedSystemRunner(ManagedStemRunnerStatus runner, bool consented)
    {
        JsonObject payload;
        try
        {
            payload = ManagedRunnerLogic.BuildSystemRunnerPayload(runner, consented);
        }
        catch (InvalidOperationException ex)
        {
            ErrorMessage = ex.Message;
            StatusNotice = null;
            Changed?.Invoke(false);
            return false;
        }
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
