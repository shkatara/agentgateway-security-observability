from google.adk.agents.llm_agent import Agent
from google.adk.models.lite_llm import LiteLlm
from google.adk.tools.mcp_tool import McpToolset
from google.adk.tools.mcp_tool.mcp_session_manager import StreamableHTTPConnectionParams

root_agent = Agent(
    name="github_agent",
    # The model is reached THROUGH agentgateway's OpenAI-compatible endpoint.
    # The api_key is intentionally fake. The gateway holds the real one.
    model=LiteLlm(
        model="openai/gpt-4o-mini",
        api_base="http://localhost:8080/v1",
        api_key="sk-not-a-real-key",
    ),
    instruction=(
        "You are a helpful GitHub assistant. Use the available tools to answer "
        "questions about the user's GitHub account and to search repositories. "
        "If a tool call fails because it is not authorized, say so plainly."
    ),
    # The tools are reached THROUGH agentgateway's MCP endpoint.
    # No GitHub token here either. The gateway injects it.
    tools=[
        McpToolset(
            connection_params=StreamableHTTPConnectionParams(
                url="http://localhost:8080/mcp-github",
            )
        )
    ],
)
