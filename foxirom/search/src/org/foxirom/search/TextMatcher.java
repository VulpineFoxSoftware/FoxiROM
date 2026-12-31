/*
 * SPDX-License-Identifier: Apache-2.0
 */

package org.foxirom.search;

import java.lang.Character.UnicodeScript;
import java.text.Normalizer;
import java.util.ArrayList;
import java.util.Collections;
import java.util.EnumSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Pattern;

/** Compares what the user types with names, ignoring case and accents. */
final class TextMatcher {
    private static final Pattern MARKS = Pattern.compile("\\p{M}+");
    private static final Pattern SEPARATORS = Pattern.compile("[^\\p{L}\\p{N}]+");

    /** They have no spaces between words. */
    private static final Set<UnicodeScript> WITHOUT_SPACES = EnumSet.of(UnicodeScript.HAN,
            UnicodeScript.HIRAGANA, UnicodeScript.KATAKANA, UnicodeScript.THAI, UnicodeScript.LAO,
            UnicodeScript.KHMER, UnicodeScript.MYANMAR);

    private TextMatcher() {}

    /** The words of a text in the form which {@link #matches} needs. */
    static List<String> getWords(CharSequence text) {
        if (text == null) {
            return Collections.emptyList();
        }
        final String plain = MARKS.matcher(Normalizer.normalize(text, Normalizer.Form.NFKD))
                .replaceAll("").toLowerCase(Locale.ROOT);
        final List<String> words = new ArrayList<>();
        for (String word : SEPARATORS.split(plain)) {
            if (!word.isEmpty()) {
                words.add(word);
            }
        }
        return words;
    }

    /** Whether one of the words starts with the typed one. */
    static boolean matches(String typed, List<String> words) {
        final boolean anywhere = WITHOUT_SPACES.contains(UnicodeScript.of(typed.codePointAt(0)));
        for (String word : words) {
            if (anywhere ? word.contains(typed) : word.startsWith(typed)) {
                return true;
            }
        }
        return false;
    }

    /**
     * How well a shortcut fits: 0 if a typed word is missing in both names. Words in the name of the
     * shortcut count more than the ones in the name of its app.
     */
    static int getScore(List<String> typed, List<String> name, List<String> appName) {
        int score = 0;
        for (String word : typed) {
            if (matches(word, name)) {
                score += 2;
            } else if (matches(word, appName)) {
                score += 1;
            } else {
                return 0;
            }
        }
        return score;
    }
}
