# AI Setter: endpoints for the Bubble screens

Version 0.2 (draft), 8 Oct 2026. Author: Kristi Çoma.

Changes in 0.2: test and live are separate environments (new header `X-Coach-Env`, new field `environment`), and live updates use option A with a secret parameter (section 8).

This is the contract between the Bubble screens and the engine (n8n and Postgres on setter.example.com). The endpoints go live during milestone 1. The example responses below are complete, so the API Connector calls can be initialised from them before the endpoints are live. Field names will not change without notice.

## 1. Basics

**Base URL:** `https://setter.example.com/webhook/api/v1`

**Who stores what:** the engine stores the Instagram connection, conversations, messages and AI state. Bubble keeps its own contact data (owner, tags, opportunities, calls, client portal). The link between both is `coach_id` plus `lead_id`.

**Headers on every call:**

| Header | Value | Notes |
|---|---|---|
| `Authorization` | `Bearer <API key>` | One key for the whole app. Mark it Private in the API Connector. Shared through a one-time link. |
| `X-Coach-Id` | Bubble unique id of the coach (User) | Always taken from Current User. |
| `X-Coach-Env` | `test` or `live` | The Bubble version that makes the call. Set it from "Isn't live version". |
| `X-Coach-Key` | The coach's key from section 2 | Not needed for `/coach/register`. |
| `Content-Type` | `application/json` | POST calls only. |

Why two keys: API Connector parameters can be changed by a logged-in user in the browser. The per-coach key makes sure a coach can never read another coach's messages by changing the coach id.

**Test and live:** the engine treats the same coach in test and in live as two different coaches, each with her own key, connection and conversations. A key only works in the environment it was created in. If the live database is copied to test, the copied keys are refused with `forbidden`; register the coach again from test to get a test key.

**Formats:**

1. All ids are strings, also when they look like numbers (Instagram ids are too long for a number field). Store `lead_id` as text.
2. All times are ISO 8601 in UTC, for example `2026-10-08T18:54:10Z`.
3. Every field is always present. Empty values are `null` or `[]`, never missing.
4. No path parameters. Everything is a query parameter (GET) or a JSON body (POST).

**Errors:** HTTP status 4xx or 5xx with this body. To read it in a workflow, tick "Include errors in response and allow workflow actions to continue" on the call.

```json
{
  "ok": false,
  "error": { "code": "window_closed", "message": "The reply window for this lead is closed." }
}
```

| HTTP | code | Meaning |
|---|---|---|
| 400 | `invalid_request` | A parameter is missing or wrong. `message` says which. |
| 401 | `unauthorized` | API key missing or wrong. |
| 403 | `forbidden` | Coach id and coach key do not match. |
| 404 | `not_found` | Coach or conversation does not exist. |
| 409 | `not_connected` | The coach has no Instagram connection. |
| 409 | `reconnect_required` | Instagram access expired or was removed. Show the Connect button again. |
| 409 | `window_closed` | Reply window closed (section 6). |
| 502 | `instagram_error` | Instagram refused or failed. `message` has the detail. |

## 2. Register a coach (once per coach)

`POST /coach/register`

Call it from a backend workflow only, the first time a coach opens the AI Setter section in that environment. Save `coach_key` on the User in a field that privacy rules show to that user only. Calling it again with the same `coach_id` and `environment` returns the same key.

Request:

```json
{ "coach_id": "1696512345678x123456789012345678", "environment": "test", "name": "Bodil Jansen" }
```

Response:

```json
{ "ok": true, "coach_id": "1696512345678x123456789012345678", "environment": "test", "coach_key": "ck_0123456789abcdef0123456789abcdef" }
```

## 3. Connect Instagram

### 3.1 Start

`POST /connect/start`

Returns a link that is valid for 10 minutes and works once. Open it in the same browser tab. The coach logs in at Instagram and is sent back to `return_url`.

Request:

```json
{ "return_url": "https://app.example.com/version-test/conversations" }
```

Response:

```json
{ "ok": true, "connect_url": "https://setter.example.com/webhook/connect/go?s=3b1f0c9e7a5d4b2e", "expires_at": "2026-10-08T19:04:10Z" }
```

`return_url` must start with a dashboard address on the allow list of that environment: a test coach can only return to a test page, a live coach only to a live page (see question 1 in section 11).

### 3.2 Return

The coach comes back on `return_url` with one or two extra parameters:

| `ig` | `reason` | Show |
|---|---|---|
| `connected` | (none) | Success. Reload the connection status. |
| `cancelled` | (none) | The coach closed or declined the Instagram screen. |
| `error` | `not_allowed` | The account has no access yet (before App Review only test accounts can connect). |
| `error` | `account_in_use` | This Instagram account is already connected to another coach. This also applies across test and live: one Instagram account can be connected in one place at a time. |
| `error` | `expired` | The link was older than 10 minutes. Start again. |
| `error` | `instagram_error` | Instagram failed. Try again. |

### 3.3 Status

`GET /connection`

```json
{
  "ok": true,
  "status": "connected",
  "username": "bodil.coaching",
  "ig_account_id": "17841400000000001",
  "connected_at": "2026-10-08T18:40:00Z",
  "setter_enabled": true
}
```

`status` is `not_connected`, `connected` or `reconnect_required`. When not connected, `username`, `ig_account_id` and `connected_at` are `null`.

### 3.4 Disconnect

`POST /disconnect` with an empty body `{}`.

```json
{ "ok": true, "status": "not_connected" }
```

The Instagram access is deleted at once. The conversations stay readable and are deleted within 30 days, unless the coach reconnects the same account before that. One Instagram account per coach.

### 3.5 Setter on or off for all leads

`POST /setter`

Request:

```json
{ "enabled": false }
```

Response:

```json
{ "ok": true, "setter_enabled": false }
```

This is the "AI Appointment Setter" switch in the header.

## 4. Conversations list

`GET /conversations`

| Parameter | Values | Default |
|---|---|---|
| `filter` | `all`, `unread`, `ai_handling`, `needs_you`, `open`, `closed` | `all` |
| `search` | Text, matches the lead's name and username | (none) |
| `limit` | 1 to 100 | 30 |
| `cursor` | `next_cursor` from the previous page | (none) |

Sorted by last message, newest first.

```json
{
  "ok": true,
  "counts": { "unread": 12, "needs_you": 2 },
  "next_cursor": null,
  "conversations": [
    {
      "lead_id": "1234567890123456",
      "name": "Sanne de Vries",
      "username": "sanne.devries",
      "profile_pic_url": "https://scontent.cdninstagram.com/v/example.jpg",
      "last_message_text": "Nee nog nie haha",
      "last_message_at": "2026-10-08T18:54:10Z",
      "last_message_sender": "lead",
      "unread_count": 1,
      "starred": false,
      "status": "open",
      "needs_you": false,
      "needs_you_reason": null,
      "ai_handling": true
    }
  ]
}
```

1. `counts` are numbers of conversations (not messages) and ignore the filter and search, so they fit the tab badges.
2. `last_message_sender` is `lead`, `coach` or `ai`.
3. `last_message_text` is at most 120 characters. For a photo or other attachment it is `null`; show a label such as "Photo" based on your own text.
4. `profile_pic_url` is a temporary link from Instagram. Show it, do not save it. It can be `null`.

## 5. Conversation detail

`GET /conversation`

| Parameter | Values | Default |
|---|---|---|
| `lead_id` | Required | |
| `limit` | 1 to 100 messages | 50 |
| `before` | `older_cursor` from the previous response, to load older messages | (none) |

```json
{
  "ok": true,
  "lead": {
    "lead_id": "1234567890123456",
    "name": "Sanne de Vries",
    "username": "sanne.devries",
    "profile_pic_url": "https://scontent.cdninstagram.com/v/example.jpg",
    "follower_count": 12800,
    "follows_coach": true,
    "coach_follows": false
  },
  "conversation": {
    "unread_count": 0,
    "starred": false,
    "status": "open",
    "needs_you": true,
    "needs_you_reason": "price",
    "needs_you_at": "2026-10-08T18:37:00Z",
    "ai_handling": false,
    "appointment_goal": "book_call"
  },
  "reply_window": {
    "open": true,
    "closes_at": "2026-10-09T18:54:10Z"
  },
  "older_cursor": null,
  "messages": [
    {
      "id": "m_10231",
      "sender": "lead",
      "source": "instagram",
      "type": "text",
      "text": "Nee nog nie haha",
      "attachment_url": null,
      "sent_at": "2026-10-08T18:54:10Z",
      "status": "received"
    },
    {
      "id": "m_10230",
      "sender": "ai",
      "source": "setter",
      "type": "text",
      "text": "Mmm alleen risico voor account ban lees ik veel? Al geprobeerd?",
      "attachment_url": null,
      "sent_at": "2026-10-08T18:37:00Z",
      "status": "sent"
    }
  ]
}
```

**Messages** are sorted newest first.

| Field | Values |
|---|---|
| `sender` | `lead`, `coach`, `ai` |
| `source` | `instagram` (typed in the Instagram app, by the lead or by the coach), `dashboard` (coach typed in the dashboard), `setter` (sent by the AI) |
| `type` | `text`, `image`, `video`, `audio`, `share`, `story_reply`, `story_mention`, `other` |
| `status` | `received` for incoming. `sending`, `sent` or `failed` for outgoing. |

1. Show the "AI" badge when `sender` is `ai`.
2. `attachment_url` is a temporary Instagram link. Show it, do not save it. For a type you do not render, show a neutral placeholder.
3. `follower_count`, `follows_coach` and `coach_follows` are `null` until Instagram provides them (only after the lead has sent a DM).
4. `appointment_goal` is always `book_call` for the pilot.

**Reply window:** when `reply_window.open` is false, disable the reply box and show the "Reply window closed" banner. `closes_at` is the moment it closes (or closed). It is 24 hours after the lead's last message now, and becomes 7 days for typed replies once Meta approves Human Agent. The screen only needs to read these two fields.

**Needs you reasons:**

| `needs_you_reason` | Suggested text |
|---|---|
| `price` | price question |
| `health` | injury or health question |
| `complaint` | complaint |
| `bot_question` | asked if this is a bot |
| `under_18` | seems under 18 |
| `wants_to_stop` | wants to stop |
| `unknown_answer` | question the AI could not answer |
| `error` | technical problem |

In milestone 1 `needs_you` is always false, because the AI arrives in milestone 2. The field already exists so the screen can be built now.

## 6. Reply as the coach

`POST /conversation/reply`

Request:

```json
{ "lead_id": "1234567890123456", "text": "Hoi Sanne, goed dat je het vraagt.", "request_id": "1696512399999x555" }
```

1. `text`: 1 to 2000 characters. Instagram allows 1000 bytes per message, so the engine splits a longer text into several messages.
2. `request_id`: any unique text per click (a Bubble unique id is fine). The same `request_id` is never sent twice, so a double click is safe.

Response:

```json
{
  "ok": true,
  "messages": [
    {
      "id": "m_10232",
      "sender": "coach",
      "source": "dashboard",
      "type": "text",
      "text": "Hoi Sanne, goed dat je het vraagt.",
      "attachment_url": null,
      "sent_at": "2026-10-08T19:01:02Z",
      "status": "sent"
    }
  ]
}
```

Possible errors: `window_closed`, `not_connected`, `reconnect_required`, `instagram_error`, `invalid_request`.

A reply from the dashboard also marks the conversation as read and pauses the AI for this lead for a while, exactly like a reply from the coach's phone.

Text only in milestone 1. Hide the image and attachment buttons and the "seen" double check for now.

## 7. Update a conversation

`POST /conversation/update`

Send `lead_id` plus only the fields you want to change.

| Field | Values | Used for |
|---|---|---|
| `read` | `true` (sets unread to 0) or `false` (marks as unread) | Opening a conversation, the envelope icon |
| `starred` | `true`, `false` | The star |
| `status` | `open`, `closed` | The Open or Closed dropdown |
| `ai_handling` | `true`, `false` | The "AI Handling" switch per lead |
| `needs_you` | `false` | Clearing "Needs you" after the coach handled it |

Request:

```json
{ "lead_id": "1234567890123456", "read": true, "starred": true }
```

Response: the same `conversation` object as in section 5.

```json
{
  "ok": true,
  "conversation": {
    "unread_count": 0,
    "starred": true,
    "status": "open",
    "needs_you": false,
    "needs_you_reason": null,
    "needs_you_at": null,
    "ai_handling": true,
    "appointment_goal": "book_call"
  }
}
```

1. Call it with `read: true` when the coach opens a conversation.
2. A new message from the lead reopens a closed conversation.
3. Unread is the dashboard's own status. Reading on the phone does not change it, and reading here does not change Instagram.

## 8. Live updates

Agreed: the engine pings Bubble (option A). On every change the engine calls a public backend workflow that the Bubble developer creates, one in test and one in live. No Bubble API token is used. The workflow checks the `secret` parameter and ignores the call when it is wrong. Each environment has its own secret, shared through a one-time link.

```json
{
  "secret": "shared-secret-of-this-environment",
  "environment": "test",
  "coach_id": "1696512345678x123456789012345678",
  "lead_id": "1234567890123456",
  "event": "message",
  "at": "2026-10-08T18:54:10Z"
}
```

1. `event` is `message`, `conversation_updated` or `connection_changed` (`lead_id` is `null` for the last one).
2. The workflow only writes `at` into a date field on the coach, and the page reloads the list and the open conversation when that field changes. No message content is stored in Bubble.
3. A ping for a test coach only goes to the test workflow, a ping for a live coach only to the live workflow.
4. The engine sends each ping once and does not wait for the answer. If a ping is lost, the next one or a page reload shows the same data, because the page always reads from the endpoints.

**Fallback while the workflow does not exist yet:** `GET /changes?since=<cursor>` every few seconds while the page is open:

```json
{ "ok": true, "changed": true, "cursor": "c_88213", "counts": { "unread": 12, "needs_you": 2 } }
```

Reload the list when `changed` is true, then send the new `cursor` next time. Leave `since` out on the first call.

## 9. Not in milestone 1

Coming in later milestones, with their own section in this document: notes and the AI summary, the settings page (offer, tone of voice, FAQ, qualification, booking, languages, never say, AI disclosure, triggers, the holding message after a handover), sending images, comment and story triggers.

Not available from Instagram: the green online dot.

## 10. Test without the screens

When the endpoints are live, every call can be tried from a terminal, for example:

```
curl -s 'https://setter.example.com/webhook/api/v1/conversations?filter=unread' -H 'Authorization: Bearer API_KEY' -H 'X-Coach-Id: COACH_ID' -H 'X-Coach-Env: test' -H 'X-Coach-Key: COACH_KEY'
```

## 11. Open points for the Bubble developer

1. Return addresses after connecting, for test and for live. Needed before the connect flow is built.
2. The two backend workflow addresses (test and live) and their secrets for section 8.
3. Is the Bubble unique id of the User the right `coach_id`, or is there a separate Coach type?
4. Anything on the screens that needs a field that is not in this document?
