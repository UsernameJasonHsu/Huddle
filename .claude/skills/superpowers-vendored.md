# Vendored Superpowers skills

Four skills copied unchanged from https://github.com/obra/superpowers
at v7.0.2, commit 22f0b463e7a5e579904dd6211a520321035526f7 (copied 2026-11-19):

- `test-driven-development/`
- `systematic-debugging/` (without `find-polluter.sh`: Huddle agents may not run it)
- `verification-before-completion/`
- `receiving-code-review/`

They are preloaded into Huddle subagents through the `skills:` field of
`.claude/agents/builder.md` and `.claude/agents/tester.md`. How they apply inside
Huddle (what wins on a conflict) is written in those agent definitions, not here;
keep these copies identical to upstream so they can be re-synced by copying again.
The Superpowers plugin itself is not installed: no SessionStart bootstrap, no other skills.
Inside the copies, `superpowers:<name>` means the skill of the same name in this folder.

## License (MIT)

MIT License

Copyright (c) 2025 Jesse Vincent

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
