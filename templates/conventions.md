# Conventions for the LocalCoder worker

This file is tool-side context: it lives in LocalCoder's state folder for this
project and is passed to the worker read-only. It is never written into the
repo. Edit it to describe how this project wants code written.

- Match the style of the surrounding code: naming, comment density, idiom.
- Keep changes small and focused on the task.
- Add or update a test for every behavior change, and make sure the new test
  would fail without the change.
- Do not reformat code you are not otherwise changing.
