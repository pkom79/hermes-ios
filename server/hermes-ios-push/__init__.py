"""Hermes observer hooks that tell a paired iPhone what needs it. Never changes a turn, model, tool call or route."""
from . import push_service as push

HOOKS = {
    "pre_llm_call": push.on_pre_llm_call,
    "pre_tool_call": push.on_pre_tool_call,
    "post_llm_call": push.on_post_llm_call,
    "on_session_end": push.on_session_end,
    "on_session_prompt": push.on_session_prompt,
    "on_session_prompt_settled": push.on_session_prompt_settled,
}


def register(ctx):
    for name, callback in HOOKS.items():
        ctx.register_hook(name, callback)
    # Agents decide on their own when to use this tool, so the server's owner turns it on: "agent_tool": true.
    if push.read_config().get("agent_tool") is True:
        from .ios_notify_tool import DESCRIPTION, SCHEMA, TOOLSET, handle
        ctx.register_tool(name="ios_notify", toolset=TOOLSET, schema=SCHEMA, handler=handle,
                          description=DESCRIPTION, emoji="📲")
