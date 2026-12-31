# Search in the app drawer

Pounce searches the names of apps on its own, also in the private space. The app FoxiSearch (`foxirom/search/`) adds shortcuts of
apps, like "New tab" of a browser. Words can be from the name of the shortcut and the name of its app: "chrome new".

FoxiSearch is a `SearchUiService`, the interface of Android for this. On a Pixel that is Android System Intelligence.
`config_defaultSearchUiService` selects it, in `foxirom/search/overlay`. Without FoxiSearch the search of apps still works.

## Privacy

A search service gets everything which the user types into the search. FoxiSearch has no permission for the internet, and
doesn't store or log anything. Android only lets the recents app use the service (`SearchUiManagerService`).

It has the permission to see all shortcuts, but not the private space. Profiles which are turned off are skipped.

## Other launchers

The Pixel Launcher and Lawnchair don't get answers yet, because the Pixel Launcher expects more data in the results than
Android describes. It searches apps on its own after 200 ms without an answer. While they aren't the recents app, the
service ignores them instead of refusing them, because the Pixel Launcher would crash.

The settings of the Pixel Launcher also crash if there is no search app at all. That's why FoxiSearch has an activity for
`GLOBAL_SEARCH`, which opens the browser. Every other search app is preferred, like the one by Google.
