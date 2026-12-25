# Last Social

**A family and friends app. Posts, photos, albums, comments and reactions, shared with the people you choose.**

A [LastDB](https://lastdb.com) app. LastDB lets you build collaborative apps without running infrastructure.

[All apps](https://lastdb.com/apps) · [Install LastDB](https://lastdb.com/docs/install) · [Build an app](https://lastdb.com/developer)

Last Social is a family and friends app on [LastDB](https://github.com/EdgeVector/lastdb).
It is the feed: posts, photos, albums, comments, and reactions, shared with the
people you choose. The Family database and its `social/*` schemas come from
[People](https://github.com/EdgeVector/people) (`people db create family --setup last-social-v1`).
Last Social is a cross-namespace consumer of that data. It does not declare the
schemas, and it does not publish them.

The repository holds a Python command (`src/`) and an iPhone app (`ios/`).

## Run it locally

From this checkout:

```sh
lastdb dev up
lastdb dev exec owner -- lastdb app install --from-checkout /path/to/people --accept-install
lastdb dev exec owner -- python3 -B /path/to/people/src/people \
  --json db create family --setup last-social-v1
lastdb dev exec owner -- lastdb app install --from-checkout . --accept-install
lastdb dev exec owner -- lastdb --db family app run last-social \
  last-social post create --db family --title "Hello" --body "A family post."
lastdb dev exec owner -- lastdb --db family app run last-social \
  last-social feed --db family
```

`lastdb dev up` starts a loopback relay and an owner node. No cloud account is
required. `last-social --help` lists the commands.
