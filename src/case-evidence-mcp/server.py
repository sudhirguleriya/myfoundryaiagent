"""MCP server that provides case evidence tools.

Each tool takes a case ID and returns evidence as a JSON object. The data
is dummy data; in production each tool would call your payment, shipping
or CRM system.

Run locally:  python server.py           (stdio, started by the engine)
Run as HTTP:  python server.py --http    (http://127.0.0.1:8000/mcp)

HTTP settings, from environment variables:
  MCP_HOST     address to listen on (default 127.0.0.1; the container uses 0.0.0.0)
  PORT         port to listen on (default 8000)
  MCP_API_KEY  if set, every HTTP request must send it in the x-api-key header
"""

import hmac
import os
import sys
from typing import Any

import uvicorn
from mcp.server.fastmcp import FastMCP
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Receive, Scope, Send

HOST = os.getenv("MCP_HOST", "127.0.0.1")
PORT = int(os.getenv("PORT", "8000"))
API_KEY = os.getenv("MCP_API_KEY", "")

# stateless_http: no per-client session is kept in memory, so any replica
# can answer any request when the container app scales out.
mcp = FastMCP("case-evidence", log_level="WARNING", host=HOST, stateless_http=True, json_response=True)

# Dummy back-end data, keyed by case ID
_PAYMENTS = {
    "CASE-1001": {"status": "CAPTURED", "amount": 89.99, "currency": "USD"},
    "CASE-1002": {"status": "CAPTURED", "amount": 45.00, "currency": "USD"},
    "CASE-1003": {"status": "DECLINED", "amount": 120.00, "currency": "USD"},
    "CASE-1004": {"status": "CAPTURED", "amount": 230.00, "currency": "USD"},
    "CASE-1005": {"status": "CAPTURED", "amount": 60.00, "currency": "USD"},
}

_SHIPMENTS = {
    "CASE-1001": {"carrier": "UPS", "tracking_id": "1Z999AA10123456784", "delivered": True},
    "CASE-1002": {"carrier": "FedEx", "tracking_id": "7712 3456 7890", "delivered": False},
    "CASE-1004": {"carrier": "DHL", "tracking_id": "JD014600006281", "delivered": True},
    "CASE-1005": {"carrier": "UPS", "tracking_id": "1Z999AA10123456799", "delivered": True},
}

_ORDERS = {
    "CASE-1001": {"order_date": "2026-10-20", "delivery_date": "2026-10-24", "days_since_delivery": 14},
    "CASE-1004": {"order_date": "2026-09-10", "delivery_date": "2026-09-15", "days_since_delivery": 45},
    "CASE-1005": {"order_date": "2026-09-10", "delivery_date": "2026-09-15", "days_since_delivery": 45},
}

_CUSTOMERS = {
    "CASE-1001": {"customer_id": "C-501", "tier": "standard", "vip": False},
    "CASE-1004": {"customer_id": "C-502", "tier": "gold", "vip": True},
    "CASE-1005": {"customer_id": "C-503", "tier": "standard", "vip": False},
}

_MESSAGES = {
    "CASE-1001": "The jacket doesn't fit, I want to send it back.",
    "CASE-1002": "My parcel never arrived.",
    "CASE-1004": "The vase arrived cracked in two places.",
    "CASE-1005": "I changed my mind about the lamp.",
}


@mcp.tool()
def get_payment_status(case_id: str) -> dict[str, Any]:
    """Get the payment status, amount and currency for a case."""
    payment = _PAYMENTS.get(case_id)
    if payment is None:
        raise LookupError(f"No payment found for {case_id}")
    return payment


@mcp.tool()
def get_transaction_log(case_id: str) -> dict[str, Any]:
    """Get the payment events and chargeback count for a case."""
    status = get_payment_status(case_id)["status"]
    events = ["AUTHORIZED", "CAPTURED"] if status == "CAPTURED" else ["AUTHORIZATION_FAILED"]
    return {"events": events, "chargebacks": 0}


@mcp.tool()
def get_shipment_tracking(case_id: str) -> dict[str, Any]:
    """Get the carrier, tracking ID and delivery status for a case."""
    return _SHIPMENTS.get(case_id, {"carrier": None, "tracking_id": None, "delivered": False})


@mcp.tool()
def get_delivery_proof(case_id: str) -> dict[str, Any]:
    """Get whether proof of delivery exists for a case, and its type."""
    delivered = get_shipment_tracking(case_id)["delivered"]
    return {"proof_available": delivered, "proof_type": "signature" if delivered else None}


@mcp.tool()
def get_customer_messages(case_id: str) -> dict[str, Any]:
    """Get the customer's latest message about a case."""
    return {"latest_message": _MESSAGES.get(case_id, "")}


@mcp.tool()
def get_order_dates(case_id: str) -> dict[str, Any]:
    """Get the order date, delivery date and days since delivery for a case."""
    order = _ORDERS.get(case_id)
    if order is None:
        raise LookupError(f"No order dates found for {case_id}")
    return order


@mcp.tool()
def get_return_policy(case_id: str) -> dict[str, Any]:
    """Get the return policy and return window in days that applies to a case."""
    return {"policy": "Standard returns", "return_window_days": 30}


@mcp.tool()
def get_customer_profile(case_id: str) -> dict[str, Any]:
    """Get the customer's ID, loyalty tier and VIP status for a case."""
    return _CUSTOMERS.get(case_id, {"customer_id": None, "tier": "unknown", "vip": False})


class ApiKeyMiddleware:
    """Rejects HTTP requests that don't send the right x-api-key header."""

    def __init__(self, app: ASGIApp, api_key: str) -> None:
        self.app = app
        self.api_key = api_key.encode()

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "http":
            supplied = dict(scope["headers"]).get(b"x-api-key", b"")
            if not hmac.compare_digest(supplied, self.api_key):
                response = JSONResponse({"error": "Missing or invalid API key"}, status_code=401)
                await response(scope, receive, send)
                return
        await self.app(scope, receive, send)


def run_http() -> None:
    if not API_KEY and HOST not in ("127.0.0.1", "localhost", "::1"):
        sys.exit("MCP_API_KEY must be set when the server listens on a non-local address.")
    app: ASGIApp = mcp.streamable_http_app()
    if API_KEY:
        app = ApiKeyMiddleware(app, API_KEY)
    uvicorn.run(app, host=HOST, port=PORT, log_level="warning")


if __name__ == "__main__":
    if "--http" in sys.argv:
        run_http()
    else:
        mcp.run(transport="stdio")
