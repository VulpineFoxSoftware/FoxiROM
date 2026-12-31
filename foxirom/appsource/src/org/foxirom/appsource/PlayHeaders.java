/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

package org.foxirom.appsource;

import com.aurora.gplayapi.net.AnonymousHeaders;
import com.aurora.gplayapi.session.PlaySession;

import java.util.Map;

/** Signs requests which gplayapi doesn't offer. In Java, because its class is "internal" for Kotlin. */
final class PlayHeaders {

    static Map<String, String> get(PlaySession session) {
        return AnonymousHeaders.INSTANCE.headers(session, /* fieldMask= */ null);
    }

    private PlayHeaders() {}
}
