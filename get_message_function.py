import os

import boto3

dynamodb = boto3.client("dynamodb")

table_name = os.environ["TABLE_NAME"]


def _extract_contact_id(event):
    """Pull the contactId out of the event.

    Supports the shapes this Lambda can be invoked with:
      1. Amazon Connect "Invoke AWS Lambda function" block:
         event["Details"]["ContactData"]["ContactId"], with the option to
         override via a flow parameter event["Details"]["Parameters"]["contactId"].
      2. A top-level {"contactId": "..."}.
      3. The chat content shape {"chatContent": {"contactId": "..."}}.
    """
    if not isinstance(event, dict):
        return None

    # 1. Amazon Connect contact flow event.
    details = event.get("Details")
    if isinstance(details, dict):
        params = details.get("Parameters")
        if isinstance(params, dict) and params.get("contactId"):
            return params["contactId"]
        contact_data = details.get("ContactData")
        if isinstance(contact_data, dict) and contact_data.get("ContactId"):
            return contact_data["ContactId"]

    # 2. Top-level contactId.
    if event.get("contactId"):
        return event["contactId"]

    # 3. Chat content shape.
    chat_content = event.get("chatContent")
    if isinstance(chat_content, dict) and chat_content.get("contactId"):
        return chat_content["contactId"]

    return None


def handler(event, context):
    """Fetch the latest stored CUSTOMER message for a chat session.

    Looks up the item in DynamoDB using the contactId from the event and
    returns the most recent customer message that was persisted.

    Expected event shape (either form works):
    {"contactId": "the chat session id"}
    {"chatContent": {"contactId": "the chat session id"}}
    """
    contact_id = _extract_contact_id(event)

    # Amazon Connect only reads a flat map of string key/value pairs from the
    # Lambda response, exposed in the contact flow as $.External.<Key>. Nested
    # objects, arrays, and null values are not supported, so every field below
    # is a top-level string.
    if not contact_id:
        return {
            "Status": "FAILED",
            "LastMessageContent": "hi",
            "Error": "Missing contactId in event",
        }

    try:
        result = dynamodb.get_item(
            TableName=table_name,
            Key={"contactId": {"S": contact_id}},
        )

        item = result.get("Item")
        if not item:
            return {
                "Status": "NOT_FOUND",
                "ContactId": contact_id,
                "LastMessageContent": "hi",
            }

        return {
            "Status": "PROCESSED",
            "ContactId": contact_id,
            # Read in the contact flow as $.External.LastMessageContent
            "LastMessageContent": item.get("latestMessage", {}).get("S", "hi"),
            "UpdatedAt": item.get("updatedAt", {}).get("S", ""),
        }
    except Exception as error:  # noqa: BLE001
        print(f"Error retrieving message: {error}")
        return {
            "Status": "FAILED",
            "ContactId": contact_id,
            "LastMessageContent": "hi",
            "Error": str(error),
        }
