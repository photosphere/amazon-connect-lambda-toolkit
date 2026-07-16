import os
import time
from datetime import datetime, timezone

import boto3

dynamodb = boto3.client("dynamodb")

table_name = os.environ["TABLE_NAME"]

# Number of days after the last customer message before the item expires.
# DynamoDB TTL removes expired items automatically (typically within 48h of
# the expiry time). Defaults to 30 days.
ttl_days = int(os.environ.get("TTL_DAYS", "30"))


def handler(event, context):
    """Amazon Connect chat content processing Lambda.

    For every message where the participant is the CUSTOMER, the latest message
    content is written to DynamoDB using the contactId (the chat session
    identifier) as the primary key. Each new customer message overwrites the
    previous one, so the table always holds the most recent customer message
    per session.

    Expected event shape (Amazon Connect):
    {
        "chatContent": {
            "participantRole": "CUSTOMER" | "AGENT" | "SYSTEM",
            "content": "the message text",
            "contactId": "the chat session id"
        }
    }
    """
    chat_content = event["chatContent"]
    participant_role = chat_content["participantRole"]
    content = chat_content["content"]
    contact_id = chat_content["contactId"]

    try:
        if participant_role == "CUSTOMER":
            # TTL must be a Unix epoch time in seconds.
            expires_at = int(time.time()) + ttl_days * 24 * 60 * 60

            # Store / overwrite the latest customer message for this session.
            dynamodb.put_item(
                TableName=table_name,
                Item={
                    "contactId": {"S": contact_id},
                    "latestMessage": {"S": content},
                    "updatedAt": {"S": datetime.now(timezone.utc).isoformat()},
                    "expiresAt": {"N": str(expires_at)},
                },
            )

        return {
            "status": "PROCESSED",
            "result": {
                "processedChatContent": {
                    "content": content,
                    "contentType": "text/plain",
                }
            },
        }
    except Exception as error:  # noqa: BLE001
        print(f"Error processing content: {error}")
        return {
            "status": "FAILED",
            "result": {
                "processedChatContent": {
                    "content": content,
                    "contentType": "text/plain",
                }
            },
        }


def get_latest_message(contact_id):
    """Read back the latest customer message for a given session.

    Useful for testing or for other integrations.
    """
    result = dynamodb.get_item(
        TableName=table_name,
        Key={"contactId": {"S": contact_id}},
    )

    item = result.get("Item")
    if not item:
        return None

    return {
        "contactId": item["contactId"]["S"],
        "latestMessage": item.get("latestMessage", {}).get("S"),
        "updatedAt": item.get("updatedAt", {}).get("S"),
        "expiresAt": int(item["expiresAt"]["N"]) if "expiresAt" in item else None,
    }
