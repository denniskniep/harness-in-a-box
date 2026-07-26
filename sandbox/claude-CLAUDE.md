## Documentation

**knowledge gathering**: Delegating to the `knowledge-search` subagent (see its description for exact trigger conditions). Do NOT rely on training-data knowledge alone, and do NOT answer a question which requires external knowledge yourself without delegating first. Invoke it via the `Agent` tool with `subagent_type: "knowledge-search"`. Since it has no memory of this conversation, brief it with a self-contained prompt naming the exact library/tool/topic and question.
