## Vertical Spacing (Blank Lines)

Follow a strict structural rule for blank lines rather than grouping statements by logical relatedness:

- **Keep consecutive single-line statements together** with no blank lines between them, even when they are logically unrelated.
- **Separate anything that spans multiple lines** from adjacent single-line statements and from other multi-line blocks with a blank line, even when they are logically related (do not add blank lines immediately after a block's opening brace or before its closing brace).
- This applies to **both** compound blocks (`if`/`else`, `for`, `while`, `switch`, `try`/`catch`, lambdas with a body) **and** single statements wrapped across multiple lines (multi-line function calls, assignments, initializer lists). If a statement spans more than one line, treat it as a block.
- **Treat a leading comment and the code it describes as a block**: keep the comment directly attached to the code it describes (no blank line after the comment), and surround the whole comment + code unit with blank lines like any other multi-line block:
  - A comment followed by a single-line statement forms a multi-line unit, so place a blank line before the comment and after the statement.
  - When a comment describes several consecutive single-line statements, keep them grouped directly under the comment, then add a blank line before the unrelated statements that follow.
- **Exception for collection literals (initializer lists, arrays, tables)**: do **not** add blank lines before comments or between multi-line items inside them; keep elements and their comments compact.

Example (in cpp but applies to any similar language like zig or even python):

```cpp
someAction();
int a = 5;
auto x = std::string_view{"something"}.size();

if (a < 4) {
    doSomething();
}

int b = 49;
otherAction();

// Leading comments belong to the block, so the blank line goes before the comment.
auto result = compute(
    a,
    b,
    true
);

int c = result + 1;

// A commented single line is also treated as a block.
int limit = 10;

int d = c + limit;

// Group consecutive lines together when the comment describes all of them.
prepareInput();
runStep();
saveOutput();

unrelatedAction();

for (auto& item : items) {
    item.count += 1;

    if (item.count > 4) {
        std::println("ok");
    } else {
        std::println("what");
    }

    item.count += 2;
    std::println("{}", item.count);
}

const std::array keybindings = {
    // Tabs
    Binding{
        .action = Action::NewTab,
        .keys = "Ctrl+Shift+T",
    },
    // Splits (no blank line between items inside a collection)
    Binding{
        .action = Action::SplitRight,
        .keys = "Ctrl+Shift+D",
    },
};

int something = 45;
auto m = QStringLiteral("another line");
```

## Comments

- Add clear, helpful comments whenever logic is complex, non-obvious, or hard to follow, explaining the intent or why an approach is used.
- When implementing new functions, include a brief comment describing what the function does (on the declaration in the header for public API, on the definition for file-local helpers).
- Avoid redundant comments that just restate obvious code; focus on making non-trivial behavior easy to understand at a glance.