---
name: committer
description: >-
  Create git commits using Conventional Commits from the current changes. Use
  when the user asks to commit working-tree or staged changes. Don't use for
  branch management, rebases, or history rewrites.
---

# Committer

1. Inspect changes with `git status` and `git diff` (including `git diff --staged`).
2. Stage only files relevant to the requested commit.
3. Write a concise Conventional Commit message:
   - Format: `<type>(<scope>): <description>`
   - Use standard types (`feat`, `fix`, `docs`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, etc.).
   - Use imperative mood, lowercase description, no trailing period.
   - Keep the subject under 72 characters. Omit unnecessary scope.
   - Add `!` for breaking changes.
4. Commit using a heredoc:

```sh
git commit -F - <<'EOF'
<subject>

<optional body>
EOF
```

## Message rules

- Keep the body concise; omit it when unnecessary.
- Wrap body lines at 72 characters.
- Never mention test results or include co-author trailers.
- Use a `BREAKING CHANGE:` footer when appropriate.
