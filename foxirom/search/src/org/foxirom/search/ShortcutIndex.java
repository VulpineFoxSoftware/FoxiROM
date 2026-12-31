/*
 * SPDX-License-Identifier: Apache-2.0
 */

package org.foxirom.search;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.LauncherApps;
import android.content.pm.LauncherApps.ShortcutQuery;
import android.content.pm.PackageManager;
import android.content.pm.ShortcutInfo;
import android.os.Handler;
import android.os.Looper;
import android.os.UserHandle;
import android.os.UserManager;
import android.util.ArrayMap;
import android.util.Log;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;

/** The shortcuts of all apps, like the ones in the menu of an app icon. Only kept in memory. */
final class ShortcutIndex extends LauncherApps.Callback {
    private static final String TAG = "FoxiSearch";

    private static final int MAX_RESULTS = 5;
    // If only the name of the app fits
    private static final int MAX_RESULTS_PER_APP = 3;

    static final class Entry {
        final ShortcutInfo shortcut;
        final String appLabel;
        final List<String> name;
        final List<String> appName;

        Entry(ShortcutInfo shortcut, CharSequence label, String appLabel, List<String> appName) {
            this.shortcut = shortcut;
            this.appLabel = appLabel;
            this.name = TextMatcher.getWords(label);
            this.appName = appName;
        }
    }

    private record Match(Entry entry, int score) {}

    private final Context mContext;
    private final LauncherApps mLauncherApps;
    private final UserManager mUserManager;

    // Only used by one background thread
    private List<Entry> mEntries = List.of();
    private volatile boolean mOutdated = true;

    ShortcutIndex(Context context) {
        mContext = context;
        mLauncherApps = context.getSystemService(LauncherApps.class);
        mUserManager = context.getSystemService(UserManager.class);
    }

    void start() {
        mLauncherApps.registerCallback(this, new Handler(Looper.getMainLooper()));
    }

    void stop() {
        mLauncherApps.unregisterCallback(this);
    }

    /** For example if the language changed. */
    void setOutdated() {
        mOutdated = true;
    }

    /** The shortcuts which fit best. */
    List<Entry> search(String text) {
        final List<String> typed = TextMatcher.getWords(text);
        if (typed.isEmpty()) {
            return List.of();
        }
        if (mOutdated) {
            mOutdated = false;
            load();
        }

        // One letter fits to nearly every app
        final boolean searchAppNames = typed.size() > 1 || typed.get(0).length() > 1;
        final List<Match> matches = new ArrayList<>();
        for (Entry entry : mEntries) {
            final int score = TextMatcher.getScore(typed, entry.name,
                    searchAppNames ? entry.appName : List.of());
            if (score > 0 && !mUserManager.isQuietModeEnabled(entry.shortcut.getUserHandle())) {
                matches.add(new Match(entry, score));
            }
        }
        // The best ones first, then in the order of the app
        matches.sort(Comparator.comparingInt((Match match) -> -match.score)
                .thenComparingInt(match -> match.entry.shortcut.getRank()));

        final List<Entry> results = new ArrayList<>();
        final Map<String, Integer> perApp = new ArrayMap<>();
        for (Match match : matches) {
            if (match.score == typed.size() && perApp.merge(
                    match.entry.shortcut.getPackage(), 1, Integer::sum) > MAX_RESULTS_PER_APP) {
                continue;
            }
            results.add(match.entry);
            if (results.size() == MAX_RESULTS) {
                break;
            }
        }
        return results;
    }

    private void load() {
        final List<Entry> entries = new ArrayList<>();
        // The private space isn't in this list
        for (UserHandle user : mLauncherApps.getProfiles()) {
            if (mUserManager.isQuietModeEnabled(user) || !mUserManager.isUserUnlocked(user)) {
                // Look again next time, it could be unlocked by then
                mOutdated = true;
                continue;
            }
            try {
                addShortcuts(user, entries);
            } catch (IllegalStateException | SecurityException e) {
                // It was locked or removed in the meantime
                Log.w(TAG, "No shortcuts of " + user, e);
                mOutdated = true;
            }
        }
        mEntries = entries;
    }

    private void addShortcuts(UserHandle user, List<Entry> entries) {
        final List<ShortcutInfo> shortcuts = mLauncherApps.getShortcuts(new ShortcutQuery()
                .setQueryFlags(ShortcutQuery.FLAG_MATCH_DYNAMIC | ShortcutQuery.FLAG_MATCH_MANIFEST),
                user);
        if (shortcuts == null) {
            return;
        }
        final Map<String, String> appLabels = new ArrayMap<>();
        for (ShortcutInfo shortcut : shortcuts) {
            CharSequence label = shortcut.getLongLabel();
            if (label == null || label.length() == 0) {
                label = shortcut.getShortLabel();
            }
            if (!shortcut.isEnabled() || label == null || label.length() == 0) {
                continue;
            }
            final String appLabel = appLabels.computeIfAbsent(shortcut.getPackage(),
                    packageName -> getAppLabel(packageName, user));
            entries.add(new Entry(shortcut, label, appLabel, TextMatcher.getWords(appLabel)));
        }
    }

    private String getAppLabel(String packageName, UserHandle user) {
        try {
            final ApplicationInfo info = mLauncherApps.getApplicationInfo(packageName, 0, user);
            return info.loadLabel(mContext.getPackageManager()).toString();
        } catch (PackageManager.NameNotFoundException e) {
            return "";
        }
    }

    @Override
    public void onPackageRemoved(String packageName, UserHandle user) {
        setOutdated();
    }

    @Override
    public void onPackageAdded(String packageName, UserHandle user) {
        setOutdated();
    }

    @Override
    public void onPackageChanged(String packageName, UserHandle user) {
        setOutdated();
    }

    @Override
    public void onPackagesAvailable(String[] packageNames, UserHandle user, boolean replacing) {
        setOutdated();
    }

    @Override
    public void onPackagesUnavailable(String[] packageNames, UserHandle user, boolean replacing) {
        setOutdated();
    }

    @Override
    public void onShortcutsChanged(String packageName, List<ShortcutInfo> shortcuts,
            UserHandle user) {
        setOutdated();
    }
}
