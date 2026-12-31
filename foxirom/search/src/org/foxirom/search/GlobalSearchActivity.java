/*
 * SPDX-License-Identifier: Apache-2.0
 */

package org.foxirom.search;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

/**
 * Opens the browser. The search bar of the home screen does the same if there is no search app.
 */
public class GlobalSearchActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        final Intent browser = Intent.makeMainSelectorActivity(
                Intent.ACTION_MAIN, Intent.CATEGORY_APP_BROWSER);
        try {
            startActivity(browser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (ActivityNotFoundException e) {
            Log.w("FoxiSearch", "No browser", e);
        }
        finish();
    }
}
