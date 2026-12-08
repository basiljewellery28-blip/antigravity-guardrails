---
name: qa-audit
description: Generates exhaustive QA test matrices, simulates end-to-end user journeys, and validates edge-case coverage across happy paths and error boundaries. Use before shipping features, cutting releases, or certifying code changes.
---

# Quality Assurance (QA) Audit & Journey Testing

## Overview

Automated unit tests check that isolated functions return expected outputs, but QA audits verify that the entire product functions as a cohesive system under adverse real-world conditions. This skill guides the construction of systematic test plans and manual/automated scenario execution.

## QA Matrix Dimensions

| Dimension | Scope | Verification Focus |
| :--- | :--- | :--- |
| **Happy Path** | Core user journey | Golden path completes smoothly with optimal ergonomics |
| **Boundary Conditions** | Min/max values, empty states | Null, zero, empty arrays, maximum payload limits, long strings |
| **Error Recovery** | Network drops, 500 errors | Informative user alerts, retry idempotency, no stuck loading spinners |
| **State Transitions** | Concurrency & race conditions | Rapid double clicks, tab switching, stale token expiration |
| **Cross-Platform** | Device & browser variants | Mobile viewport, responsive breakpoints, light/dark themes |

## Worst-Case Data

Fill each component under audit with hard but plausible values, injected only at the mock or fixture boundary (a real database or remote API stays untouched):

- **Names**: diacritics (`Zoë Ñúñez-Øberg`), CJK, right-to-left (Arabic, Hebrew), emoji with ZWJ sequences.
- **Unbreakable strings**: long emails and URLs, German and Finnish compound words.
- **Shape**: locale-formatted numbers (`1.234.567,89`), long lists, every optional field missing.

Check each rendered value against its real limit (schema column, validator, `maxLength`) and flag front-end/back-end mismatches. Render empty, one and many states at 320 px, the widest layout, 200% zoom, dark mode and RTL. Grade each finding **Broken**, **Ugly** or **Fragile**, each with its fix.

## QA Execution Loop

1. **MAP**: Identify every entry point and decision branch in the feature.
2. **MATRIX**: Generate a table of specific test cases covering each dimension, plus the worst-case data pass.
3. **EXECUTE**: Run automated tests or execute scenarios via browser tools.
4. **DOCUMENT**: Record test artifacts, screenshots, and response times.
5. **CERTIFY**: Issue formal QA sign-off only when all critical and blocker items pass.

