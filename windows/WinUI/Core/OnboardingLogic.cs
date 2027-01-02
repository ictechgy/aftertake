using System;
using System.Collections.Generic;

namespace AfterTake.Core;

public enum LibrarySpotlightStep { ImportSong, ProjectList, AiStatus }
public enum SongSpotlightStep { Mark, Stage, Panel, Save }
public enum ContextualGuide { DetailOpened, DetailClosed, CheckupTab, MasterTab, Spectrogram, MarkerDetail, Stems, StemsDownload }

public sealed class OnboardingLogic(AppPreferences preferences, bool suppressed)
{
    public static bool Suppressed(bool selfCheck, Func<string, string?> env) =>
        selfCheck || env("AFTERTAKE_TEST") == "1" || env("AFTERTAKE_SKIP_ONBOARDING") == "1";

    public bool ShouldShowFirstLaunchLanguage(bool hasProjects, bool debug = false) =>
        !suppressed && !debug && !hasProjects && !preferences.LanguagePromptSeen &&
        !preferences.LibraryTourSeen && !preferences.SpotlightTourSeen && !preferences.OnboardingSkipped;

    public int Index { get; private set; }
    public int Count { get; private set; }
    public bool IsOpen => Count != 0;
    public bool Library { get; private set; }
    public ContextualGuide? Guide { get; private set; }
    private bool _isReplay;
    private bool _welcomeReady;

    public void ArmWelcomeThankYou()
    {
        if (!suppressed && !preferences.WelcomeThankYouSeen
            && string.IsNullOrWhiteSpace(preferences.LastSeenReleaseNotesVersion))
            preferences.WelcomeThankYouPending = true;
    }

    public bool TakeWelcomeThankYouReady()
    {
        if (!_welcomeReady) return false;
        _welcomeReady = false;
        return true;
    }

    public bool ShouldShowFeedbackTip(bool modalOpen, bool firstLaunchPending) =>
        !suppressed && !preferences.FeedbackTipSeen && !IsOpen && !modalOpen
        && !firstLaunchPending && !preferences.WelcomeThankYouPending && !_welcomeReady;

    public bool DismissFeedbackTip()
    {
        if (preferences.FeedbackTipSeen) return false;
        preferences.FeedbackTipSeen = true;
        return true;
    }

    public bool Start(bool library, bool replay = false)
    {
        if (suppressed || IsOpen) return false;
        if (replay)
        {
            preferences.OnboardingSkipped = false;
            preferences.GuidesSeen.Clear();
        }
        else if (preferences.OnboardingSkipped || (library ? preferences.LibraryTourSeen : preferences.SpotlightTourSeen)) return false;
        Library = library;
        _isReplay = replay;
        Count = library ? Enum.GetValues<LibrarySpotlightStep>().Length : Enum.GetValues<SongSpotlightStep>().Length;
        return true;
    }

    private static string Key(ContextualGuide guide) =>
        guide is ContextualGuide.DetailClosed or ContextualGuide.DetailOpened ? "DetailToggle" : guide.ToString();

    /// <summary>Whether the open marker shows what its guide explains: the request card or the sound buttons, or fixes
    /// to choose from. One that only waits on AI does not, and the guide is left for a later marker.</summary>
    public static bool CanShowMarkerDetailGuide(bool hasAskAnchors, bool isComparable) => hasAskAnchors || isComparable;

    /// <summary>A guide to what the user just opened. The song tour comes first: until it has been seen, a guide
    /// would only take its place.</summary>
    public bool Trigger(ContextualGuide guide, int stepCount = 1)
    {
        if (suppressed || IsOpen || !preferences.SpotlightTourSeen || preferences.OnboardingSkipped || preferences.GuidesSeen.GetValueOrDefault(Key(guide))) return false;
        Library = false;
        Guide = guide;
        Index = 0;
        Count = Math.Max(1, stepCount);
        return true;
    }

    /// <summary>To one of the tour's steps (its dots).</summary>
    public void GoTo(int index)
    {
        if (IsOpen) Index = Math.Clamp(index, 0, Count - 1);
    }

    public void Previous() => Index = Math.Max(0, Index - 1);
    public void Next()
    {
        if (Index + 1 >= Count) Skip();
        else Index++;
    }

    public void Skip()
    {
        if (!IsOpen) return;
        bool finishedInitialLibrary = Guide is null && Library && !_isReplay;
        _isReplay = false;
        if (Guide is { } guide) preferences.GuidesSeen[Key(guide)] = true;
        else if (Library) preferences.LibraryTourSeen = true;
        else preferences.SpotlightTourSeen = true;
        if (finishedInitialLibrary && !suppressed && preferences.WelcomeThankYouPending && !preferences.WelcomeThankYouSeen)
        {
            preferences.WelcomeThankYouPending = false;
            preferences.WelcomeThankYouSeen = true;
            _welcomeReady = true;
        }
        Guide = null;
        Index = Count = 0;
    }

    public void DisableAll()
    {
        preferences.WelcomeThankYouPending = false;
        _welcomeReady = false;
        Skip();
        preferences.OnboardingSkipped = true;
        preferences.LibraryTourSeen = preferences.SpotlightTourSeen = true;
        foreach (var guide in Enum.GetValues<ContextualGuide>()) preferences.GuidesSeen[Key(guide)] = true;
    }
}
