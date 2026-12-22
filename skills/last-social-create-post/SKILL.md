---
name: last-social-create-post
description: "Create and verify a text post in a specified Last Social database when the user has asked to share it."
---

# Share a text post

Confirm the intended audience, target database and final wording from the request. If any is ambiguous, ask before posting. Use an existing database. A post becomes visible to its readers. Do not change membership or sharing grants.

Set `db` to the database name or ID and `body_file` to the approved UTF-8 text file (at most 32 KiB). For a short message, use `--body "$body"` in place of `--body-file "$body_file"`. The title is optional.

```sh
lastdb --db "$db" app run last-social last-social post create --db "$db" --body-file "$body_file" --json
```

Read back the returned `post_id` from the same database.

```sh
lastdb --db "$db" app run last-social last-social show social/Post "$post_id" --db "$db" --json
```

Check the text and optional title. Return the database, post ID and verification result. A create assigns a fresh ID. If the result is uncertain, inspect the feed before considering another create to avoid duplicate posts.
