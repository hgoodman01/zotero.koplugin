# Zotero for KOReader

This addon for [KOReader](https://github.com/koreader/koreader) allows you to view your Zotero collections.

> [!NOTE]
> **Beta version**! Please report bugs, pull requests are welcome.

<div align="center"><img width="600" alt="Screenshot of this plugin displaying a list of papers alongside a search button" src="https://raw.githubusercontent.com/stelzch/screencasts/main/zotero-koplugin-screenshot.png"></div>

## Features
* Browse your Zotero library like a bookshelf: collections and subcollections
  with item counts, one row per item (title and author), file type, and a ✓ for
  files already on the device
* Recently opened, Downloaded, All items and Unfiled views
* Search across title, all authors, year, tags, publisher, series, DOI, ISBN
  and collection names (every word must match)
* Sort by title (natural order, so "LW 2" comes before "LW 10"), author, year
  or date added
* Hidden collections: hide a collection (for example a catalogue of physical
  books) from browsing and search. An item is only hidden when every collection
  it is in is hidden
* Long-press an item for details, download for offline, or remove the download
  (highlights are kept); long-press a collection to download all of it
* PDF and EPUB, uploaded or saved from the web; WebDAV or Zotero storage
* Optional (off by default): open PDFs in KOReader's reflow mode (with two-column detection) the first
  time. Turn it off for one book in the reader or by long-pressing the item;
  turn the default off in Settings
* Read and highlight with KOReader as usual; highlights live in the usual
  sidecar next to the downloaded file
* Remembers where you were, so it works well as a tab in Simple UI or a gesture
* Syncs quietly when opened if the device is already online (every 6 hours at most)
* "Zotero Open" and "Zotero Sync" dispatcher actions for gestures and tabs

Downloaded files are kept in `<KOReader data dir>/zotero/storage/<item key>/`
(on Kobo: `.adds/koreader/zotero/storage`), outside your normal book folders.

### Use it as a Simple UI tab
Simple UI > Quick Actions > create a custom action, choose the dispatcher
action "Zotero Open", then put that action in a bottom-bar tab slot.

### Fixes in this fork
* WebDAV: updated attachments replace the old copy; the .zip is deleted after extraction
* Files saved from the web (link mode imported_url) open instead of being refused
* "Check WebDAV connection" no longer reports success on 404, 5xx or no connection
* Annotation and note items are not stored on the device
* Items emptied from the Zotero trash are removed on the next sync
* Network timeouts; Wi-Fi is turned on through KOReader's network manager
* Search no longer crashes on characters such as ( + [
* Partial downloads are removed on failure

## Installation Guide
1. Copy the files in this repository to `<KOReader>/plugins/zotero.koplugin`
2. Obtain an API token for your account by generating a new key in your [Zotero Settings](https://www.zotero.org/settings/keys). Note the userID and the private key.
3. Set your credentials for Zotero either directly in KOReader or edit the configuration file as described [below](#manual-configuration).

In KOReader, the Zotero plugin will be visible in the search tab (magnifying glass icon) inside the top menu.

### Differences to previous  versions
In previous versions, you had to copy your entire Zotero directory to your device.
The new version however works with the Zotero Web API and downloads attachments ad-hoc.
If you are not interested in syncing your collection and would rather access your entire collection offline, you can take a look at version [0.1](https://github.com/stelzch/zotero.koplugin/releases/tag/0.1).

## Configuration

### WebDAV support
If you do not want to pay Zotero for more storage, you can also store the attachments in a WebDAV folder like [Nextcloud](https://nextcloud.com).
You can read more about how to set up WebDAV in the [Zotero manual](https://www.zotero.org/support/sync).

The WebDAV URL should point to a directory named zotero. If you use Nextcloud, it will look similar to this: [http://your-instance.tld/remote.php/dav/files/your-username/zotero](). It is probably a good idea to use an app password instead of your user password, so that you can easily revoke it in the security settings should you ever lose your device.

### Manual configuration

If you do not want to type in the account credentials on your E-Reader, you can also edit the settings file directly.
Edit the `zotero/meta.lua` file inside the koreader directory and supply needed values:
```lua
-- we can read Lua syntax here!
return {
    ["api_key"] = "", -- API secret key
    ["user_id"] = "", -- API user ID, should be an integer number
    ["webdav_enabled"] = false,
    ["webdav_url"] = "", -- URL to WebDAV zotero directory
    ["webdav_user"] = "",
    ["webdav_password"] = "",
}
```
