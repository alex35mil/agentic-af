# Converted Epic board setup

Read this when Epic conversion turns a queued GitHub issue with a Deliverable Kind into an Epic. `start_epic` refuses such an issue, since it's Task work; every other Epic, adopted or new, starts with `start_epic`, which runs these checks and returns these writes in code.

After `init_github_epic` initializes the Epic from the issue:

1. Call `get_me` and set its login as the only assignee with one `issue_write` update.
2. Call `set_activity` with `planning` and run what it returns.
3. Read the issue's labels and call `prepare_label_mutation` with no selection, so its Kind label becomes the Epic's ([labels](../shared.md#labels)). Apply the set when it changed.

A Linear issue can't become a Project: conversion creates a new Project, which `start_epic` starts as new work.
