# Documents and wording

- Keep `README.md` concise and limited to the stable product. Explain why Drinky exists, onboarding,
  main features and integrations. It is not a manual. Omit transient interface details, such as
  notice wording, presentation and timings. Ask before documenting a new feature there.
- Use `BACKLOG.md` for explicit backlog requests and unfinished work the user requested. Name a
  trigger only when an event must come first.
- Use `Drinky` in prose and user-facing text. Format the machine name `drinky` as code. Never start
  a sentence with lowercase `drinky`. Reserve `DRINKY` for environment variables.
- Apply the [writing skill](../.agents/skills/writing/SKILL.md) to user-facing text in code. Use
  type names for their concepts and a colon between a key and its value. Put dynamic error names in
  complete sentences: `Drinky could not open {path} because of error {name}.` Preserve meaning and
  terminal width limits when rewording text.
- Blog posts and previews in `www/blog/` follow the author's voice. They can include bylines,
  first-person prose and contractions. See [the publishing instructions](blog.md).
- Keep the demo terminal in `www/index.html` consistent with the key hints, transcript blocks, work
  row, animated input frame and status line. Match wording, roles, width reductions and timings.
