## graphify

A knowledge graph covers every repo under /Users/Shiva/Projects, with god nodes, community structure and cross-file relationships. It's saved outside this repo, in /Users/Shiva/Projects/graphify-out/, and it isn't committed. Pass `--graph /Users/Shiva/Projects/graphify-out/graph.json` to the graphify commands below, since this repo has no graph of its own.

Rules:
- When /Users/Shiva/Projects/graphify-out/graph.json exists, run `graphify query "<question>" --graph /Users/Shiva/Projects/graphify-out/graph.json` before your first grep, search or source-file read for a codebase question, and put this rule in every subagent prompt that explores code. Read raw files only for lines the graph or an earlier read already located. Use `graphify path "<A>" "<B>" --graph <same path>` for relationships and `graphify explain "<concept>" --graph <same path>` for focused concepts. These return a scoped subgraph, usually much smaller than GRAPH_REPORT.md or raw grep output.
- If /Users/Shiva/Projects/graphify-out/wiki/index.md exists, use it for broad navigation instead of raw source browsing.
- Read /Users/Shiva/Projects/graphify-out/GRAPH_REPORT.md only for broad architecture review or when query, path and explain do not surface enough context.
- After modifying code, run `graphify update /Users/Shiva/Projects` from the Projects folder to keep the graph current (AST-only, no API cost). Don't run `graphify update .` inside a repo: it would create a second graph.
