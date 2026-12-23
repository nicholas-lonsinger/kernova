---
name: Review Debt
about: A code-review finding that clears the severity bar and is separate work from the change under review
title: ""
labels: ["Review Debt"]
---

<!-- Set the issue's type, which this template cannot: Bug for a defect, Task for anything else (`gh issue create --type`). -->

## Found during

<!-- PR #N, or the file under review — and, for a PR, why its fix would make that PR about two things. -->

## Description

<!-- What happens vs. what was expected, with the evidence: the symbols involved, exact error or log text, a defect verified in the code. A theory from a quick read stays out; one earned by a traced path, an instrumented repro, or a bisect goes under the Hypothesis heading below. -->

## Reached by

<!-- The user gesture or supported automated flow that produces this, traced — never "a caller could". For a coverage finding, the new or changed behavior no test pins. Nothing to write here means the finding fails the severity bar: dismiss it instead of filing. A defect users would almost never hit is filed only when a redesign would remove it by construction — say that one exists and why — or, when it can lose user data, with its traced path. -->

## Location

<!-- Symbol names and file paths — never line numbers, which drift within an edit or two. -->

## Context for whoever picks this up

<!-- What this session learned that the sections above don't hold: how it came up, what was ruled out or left untested, constraints found, what the maintainer said. Options weighed go in with their costs, none recommended: the session that picks this up investigates and chooses. Nothing to add: delete this section. -->

## Hypothesis (unverified — re-verify before acting)

<!-- Delete unless a traced code path, an instrumented repro, or a bisect earned it. State the evidence and how it was obtained. -->
