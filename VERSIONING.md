# Last Social compatibility

Last Social 0.7.0 requires App API 6 and People `^5.0.0`. The command line,
JSON feed, attachments, phone pairing and sharing flows are still evolving.
The app is experimental. Increment the minor version on an incompatible
change and the patch version on a compatible fix.

Preserve the seven social schema names, primary keys, original photo hashes,
thumbnail metadata and existing post and album records. Keep recovery,
paired identity and device identity separate. An expiring device credential
must never silently become persistent. Qualify restore and pairing on the
actual app before distribution.

`lastdb-app.json` supplies the app version. The SDK revision, embedded core
revision, Apple build number and setup document have independent lifecycles.
Keep older releases available to nodes that serve their API.

0.7.0 changes the feed JSON: a thumbnail no longer has `data` unless the
caller passes `feed --thumbnail-data`.
