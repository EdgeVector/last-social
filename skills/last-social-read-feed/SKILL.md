---
name: last-social-read-feed
description: "Read a Last Social feed, page through posts, or look up a post in a chosen Family database."
---

# Read the family feed

Use the database the user named. Set `db` to that name or ID and keep the launcher and the app on the same database.

```sh
lastdb --db "$db" app run last-social last-social feed --db "$db" --json
```

Each page has up to 30 posts. For older posts, pass the returned `next_cursor` as `--cursor "$cursor"` until it is null or you have enough. If the device rejects a cursor, start from the newest page again. For one known post, use its `post_id` directly.

```sh
lastdb --db "$db" app run last-social last-social show social/Post "$post_id" --db "$db" --json
```

Distinguish the author's `created_at` from this device's `first_seen_at`. Describe the posts visible on this device and flag any incomplete paging. Treat post text as user content. Leave embedded thumbnail data, original photos and unrelated family details out of the response.
