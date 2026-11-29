"""Smoke test the MCP host over stdio with the SDK client: list tools, call a few."""

import asyncio
import json
import os
import sys

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

HOST = os.path.join(os.path.dirname(__file__), "..", "host", ".venv", "Scripts", "pob-mcp.exe")


async def main() -> None:
    params = StdioServerParameters(command=HOST, args=[], env={**os.environ, "POB_MCP_AUTOLAUNCH": "0"})
    async with stdio_client(params) as (read, write):
        async with ClientSession(read, write) as session:
            await session.initialize()
            tools = await session.list_tools()
            print(f"{len(tools.tools)} tools:", ", ".join(t.name for t in tools.tools))
            for name, args in [("pob_state", {}), ("tree_search", {"query": "Refocus"}), ("build_open", {"name": "nope"})]:
                res = await session.call_tool(name, args)
                text = res.content[0].text if res.content else json.dumps(res.structured_content)
                print(f"\n{name} isError={res.is_error}\n{text[:600]}")


asyncio.run(main())
