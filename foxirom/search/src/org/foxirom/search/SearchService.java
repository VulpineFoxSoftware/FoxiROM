/*
 * SPDX-License-Identifier: Apache-2.0
 */

package org.foxirom.search;

import android.app.search.Query;
import android.app.search.SearchContext;
import android.app.search.SearchSessionId;
import android.app.search.SearchTarget;
import android.app.search.SearchTargetEvent;
import android.content.res.Configuration;
import android.os.Bundle;
import android.service.search.SearchUiService;
import android.util.ArraySet;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;

/**
 * Answers the search of the app drawer, see docs/search.md of FoxiROM. It never stores or logs what
 * the user types.
 */
public class SearchService extends SearchUiService {
    // Pounce. Other launchers expect more than this in the results, or can search on their own if
    // nobody answers.
    private static final String LAUNCHER = "com.android.launcher3";

    /** Name of the app, for {@link SearchTarget#getExtras()}. */
    private static final String EXTRA_APP_LABEL = "foxirom_app_label";

    private final Set<SearchSessionId> mSessions = new ArraySet<>();
    private final ExecutorService mExecutor = Executors.newSingleThreadExecutor();
    private ShortcutIndex mShortcuts;
    private volatile Query mLastQuery;

    @Override
    public void onCreate() {
        super.onCreate();
        mShortcuts = new ShortcutIndex(this);
        mShortcuts.start();
    }

    @Override
    public void onDestroy() {
        mShortcuts.stop();
        mExecutor.shutdown();
        super.onDestroy();
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        mShortcuts.setOutdated();
    }

    @Override
    public void onSearchSessionCreated(SearchContext context, SearchSessionId sessionId) {
        super.onSearchSessionCreated(context, sessionId);
        if (LAUNCHER.equals(context.getPackageName())) {
            mSessions.add(sessionId);
        }
    }

    @Override
    public void onDestroy(SearchSessionId sessionId) {
        mSessions.remove(sessionId);
    }

    @Override
    public void onQuery(SearchSessionId sessionId, Query query,
            Consumer<List<SearchTarget>> callback) {
        if (!mSessions.contains(sessionId)) {
            return;
        }
        mLastQuery = query;
        mExecutor.execute(() -> {
            // The user already typed the next letter
            if (query == mLastQuery) {
                callback.accept(getResults(query.getInput()));
            }
        });
    }

    @Override
    public void onNotifyEvent(SearchSessionId sessionId, Query query, SearchTargetEvent event) {
        // It doesn't learn from the user
    }

    private List<SearchTarget> getResults(String text) {
        final List<SearchTarget> targets = new ArrayList<>();
        for (ShortcutIndex.Entry entry : mShortcuts.search(text)) {
            final Bundle extras = new Bundle();
            extras.putString(EXTRA_APP_LABEL, entry.appLabel);
            targets.add(new SearchTarget.Builder(SearchTarget.RESULT_TYPE_SHORTCUT,
                    SearchTarget.LAYOUT_TYPE_ICON_ROW,
                    entry.shortcut.getPackage() + "/" + entry.shortcut.getId())
                    .setPackageName(entry.shortcut.getPackage())
                    .setUserHandle(entry.shortcut.getUserHandle())
                    .setShortcutInfo(entry.shortcut)
                    .setExtras(extras)
                    .build());
        }
        return targets;
    }
}
