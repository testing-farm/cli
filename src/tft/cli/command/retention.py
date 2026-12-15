# Copyright Contributors to the Testing Farm project.
# SPDX-License-Identifier: Apache-2.0

import urllib.parse
from typing import Optional

import requests
import typer
from rich.table import Table  # type: ignore

from tft.cli.commands import OPTION_API_TOKEN, OPTION_API_URL, check_token
from tft.cli.utils import (
    authorization_headers,
    console,
    exit_error,
    extract_uuid,
    format_datetime_str,
    handle_400_response,
    handle_401_response,
    handle_422_response,
    handle_response_errors,
    install_http_retries,
)


def retention(
    request_id: str = typer.Argument(..., help="Testing Farm request ID or URL."),
    duration: Optional[str] = typer.Argument(None, help="New retention period (e.g. '7d', '3m', '1y')."),
    api_url: str = OPTION_API_URL,
    api_token: Optional[str] = OPTION_API_TOKEN,
) -> None:
    """Inspect or update artifact retention for a Testing Farm request."""
    _request_id = extract_uuid(request_id)
    url = urllib.parse.urljoin(api_url, f"/v0.1/requests/{_request_id}")
    session = requests.Session()
    install_http_retries(session)

    token = check_token(api_url, api_token) if duration is not None else ""
    try:
        if duration is None:
            response = session.get(url)
        else:
            payload = {"settings": {"artifacts": {"retention": duration}}}
            response = session.patch(url, json=payload, headers=authorization_headers(token))
    except requests.exceptions.RequestException as exc:
        exit_error(f"Failed to connect to Testing Farm API: {exc}")

    if response.status_code == 404:
        exit_error(f"Request '{_request_id}' was not found. Verify the request ID is correct.")
    if duration is not None:
        if response.status_code == 401:
            handle_401_response(response)
        if response.status_code == 400:
            handle_400_response(response, api_url, token)
        if response.status_code == 422:
            handle_422_response(response)
        if response.status_code in (403, 409):
            try:
                message = response.json().get('message') or response.text
            except (requests.exceptions.JSONDecodeError, AttributeError):
                message = response.text
            prefix = "Permission denied for" if response.status_code == 403 else "Cannot update retention for"
            exit_error(f"{prefix} request '{_request_id}': {message}")
    handle_response_errors(response)

    try:
        data = response.json()
    except requests.exceptions.JSONDecodeError:
        data = None
    if not isinstance(data, dict):
        exit_error(f"Unexpected response from API for request '{_request_id}'.")

    ret = ((data.get('settings') or {}).get('artifacts') or {}).get('retention') or duration
    if duration is not None:
        console.print(f"✅ Retention period updated to [blue]{ret}[/blue].")

    table = Table(show_header=False, box=None, padding=(0, 1))
    table.add_row("[bold magenta]Request ID[/bold magenta]", data.get('id', _request_id))
    table.add_row("[bold magenta]Retention Period[/bold magenta]", ret or "N/A")
    table.add_row(
        "[bold magenta]Expiration Date[/bold magenta]",
        format_datetime_str(data.get('artifacts_expire_at'), show_utc=True),
    )
    if duration is None:
        table.add_row(
            "[bold magenta]Artifacts Removed[/bold magenta]",
            format_datetime_str(data.get('artifacts_removed_at'), show_utc=True),
        )
    console.print(table)
