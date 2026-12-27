---
name: bug-fixes
description: Load before you fix a bug, including a regression found during review.
user-invocable: false
---

# Bug fixes

Before editing, trace the callers. Check that the repair preserves their contracts. Keep documented
behavior unless the request changes it.

Project instructions can limit which fixes need a regression test.

1. Write the regression test before changing the implementation.
2. Run it and confirm that the bug causes the failure.
3. Fix the bug and run the same test. Confirm that it passes.

If the test cannot come first, explain why. Write the fix, then the test. Withdraw only the fix and
confirm that the test fails for the bug. Reapply the fix and confirm that the test passes. If no
test is possible, explain why and make the fix.
