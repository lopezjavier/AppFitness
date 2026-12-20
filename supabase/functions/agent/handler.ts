// Pure request handler for the `agent` Edge Function (T-333, ADR-115).
//
// Contract: POST JSON { "operation": ... } with `Authorization: Bearer af_agent_...`
// (a scoped personal access token minted by create_agent_token; verify_jwt is off because
// this function does its own PAT auth — the token is NOT a Supabase/Google session).
// The user is always derived from the token server-side; a user_id in the body is ignored.
//
// Operations and required scopes:
//   search      { query, limit? }                                   food:search
//   log_food    { food_id, date, meal_slot_code|meal_slot_id|meal_slot_label,
//                 amount, portion_label?, cooking_method?,
//                 idempotency_key }                                 food:log
//   log_comida  { template_id, date, meal_slot_*?, idempotency_key } food:log
//   undo        { entry_ids? | group_id, idempotency_key }          food:undo
//   day_summary { date }                                            food:summary
//
// Mutations are idempotent per (user, operation, idempotency_key), atomically in SQL
// (agent_mutate): a replay with the same request returns the stored response without
// re-running; the same key with a different request is a 409. There is no in-progress
// state: claim, mutation and stored response commit together or not at all.
// Errors use the shared { error: { code, message } } contract and never echo the token.

import {
    bearerToken,
    errorResponse,
    jsonResponse,
    methodNotAllowed,
} from "../_shared/errors.ts";
import { sha256Hex } from "../_shared/hash.ts";

export type AgentIdentity = {
    userId: string;
    tokenId: string;
    scopes: string[];
};

export type AgentDeps = {
    /** Resolves a PAT to its owner/scopes, or null when missing, revoked or expired. */
    authenticate: (token: string) => Promise<AgentIdentity | null>;
    /** Operations by this token in the last minute (rate limit). */
    recentOperationCount: (tokenId: string) => Promise<number>;
    /** Audit row for a read operation (mutations audit inside agent_mutate). */
    recordAudit: (
        identity: AgentIdentity,
        operation: string,
    ) => Promise<void>;
    /**
     * Runs one agent_* SQL function; throws AgentRpcError with a mapped status.
     * Mutations go through agent_mutate, which claims the idempotency key,
     * runs the mutation and stores the response in one SQL transaction, and
     * returns { result, idempotent_replay }.
     */
    rpc: (name: string, args: Record<string, unknown>) => Promise<unknown>;
};

export class AgentRpcError extends Error {
    constructor(readonly status: number, message: string) {
        super(message);
        this.name = "AgentRpcError";
    }
}

const RATE_LIMIT_PER_MINUTE = 60;
const MAX_BODY_BYTES = 16_384;
const OPERATIONS = ["search", "log_food", "log_comida", "undo", "day_summary"];
const SCOPES: Record<string, string> = {
    search: "food:search",
    log_food: "food:log",
    log_comida: "food:log",
    undo: "food:undo",
    day_summary: "food:summary",
};
const MUTATIONS = new Set(["log_food", "log_comida", "undo"]);
const MEAL_CODES = ["breakfast", "lunch", "snack", "dinner"];
const COOKING_METHODS = ["raw", "griddle", "air_fryer", "fried"];
const UUID_RE =
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

type Body = Record<string, unknown>;

function invalid(message: string): Response {
    return errorResponse("INVALID_INPUT", message);
}

function isUuid(value: unknown): value is string {
    return typeof value === "string" && UUID_RE.test(value);
}

function isDate(value: unknown): value is string {
    if (typeof value !== "string" || !DATE_RE.test(value)) return false;
    const parsed = new Date(`${value}T00:00:00Z`);
    return !Number.isNaN(parsed.getTime()) &&
        parsed.toISOString().slice(0, 10) === value;
}

/** Meal slot selector shared by log_food/log_comida; null when invalid. */
function mealSlotArgs(
    body: Body,
    required: boolean,
): Record<string, unknown> | null {
    const id = body.meal_slot_id ?? null;
    const code = body.meal_slot_code ?? null;
    const label = body.meal_slot_label ?? null;
    if (id === null && code === null && label === null) {
        return required ? null : {
            p_meal_slot_id: null,
            p_meal_slot_code: null,
            p_meal_slot_label: null,
        };
    }
    if (id !== null && !isUuid(id)) return null;
    if (code !== null && !MEAL_CODES.includes(code as string)) return null;
    if (
        label !== null &&
        (typeof label !== "string" || label.trim().length < 1 ||
            label.trim().length > 50)
    ) return null;
    return {
        p_meal_slot_id: id,
        p_meal_slot_code: code,
        p_meal_slot_label: typeof label === "string" ? label.trim() : null,
    };
}

/** Validates the body and builds the RPC call; null + message when invalid. */
function rpcCall(
    identity: AgentIdentity,
    operation: string,
    body: Body,
): { name: string; args: Record<string, unknown> } | { error: string } {
    const user = { p_user_id: identity.userId };
    switch (operation) {
        case "search": {
            const query = typeof body.query === "string"
                ? body.query.trim()
                : "";
            if (query.length < 2 || query.length > 60) {
                return { error: "query must be between 2 and 60 characters" };
            }
            const limit = body.limit ?? 10;
            if (
                typeof limit !== "number" || !Number.isInteger(limit) ||
                limit < 1 || limit > 25
            ) return { error: "limit must be an integer between 1 and 25" };
            return {
                name: "agent_search_candidates",
                args: { ...user, p_query: query, p_limit: limit },
            };
        }
        case "log_food": {
            if (!isUuid(body.food_id)) {
                return { error: "food_id must be a uuid" };
            }
            if (!isDate(body.date)) return { error: "date must be YYYY-MM-DD" };
            const slot = mealSlotArgs(body, true);
            if (!slot) {
                return {
                    error:
                        "meal_slot_code (breakfast|lunch|snack|dinner), meal_slot_id or meal_slot_label is required",
                };
            }
            const amount = body.amount;
            if (
                typeof amount !== "number" || !Number.isFinite(amount) ||
                amount <= 0 || amount > 5000
            ) return { error: "amount must be between 0 and 5000" };
            const portion = body.portion_label ?? null;
            if (
                portion !== null &&
                (typeof portion !== "string" || portion.trim().length > 100)
            ) return { error: "portion_label must be at most 100 characters" };
            const cooking = body.cooking_method ?? "raw";
            if (!COOKING_METHODS.includes(cooking as string)) {
                return {
                    error:
                        "cooking_method must be raw, griddle, air_fryer or fried",
                };
            }
            return {
                name: "agent_log_food",
                args: {
                    ...user,
                    p_food_id: body.food_id,
                    p_log_date: body.date,
                    ...slot,
                    p_amount: amount,
                    p_portion_label: typeof portion === "string"
                        ? portion.trim() || null
                        : null,
                    p_cooking_method: cooking,
                },
            };
        }
        case "log_comida": {
            if (!isUuid(body.template_id)) {
                return { error: "template_id must be a uuid" };
            }
            if (!isDate(body.date)) return { error: "date must be YYYY-MM-DD" };
            const slot = mealSlotArgs(body, false);
            if (!slot) return { error: "invalid meal slot selector" };
            return {
                name: "agent_log_comida",
                args: {
                    ...user,
                    p_template_id: body.template_id,
                    p_log_date: body.date,
                    ...slot,
                },
            };
        }
        case "undo": {
            const ids = body.entry_ids ?? null;
            const group = body.group_id ?? null;
            if (
                ids !== null &&
                (!Array.isArray(ids) || ids.length === 0 || ids.length > 100 ||
                    !ids.every(isUuid))
            ) return { error: "entry_ids must be 1-100 uuids" };
            if (group !== null && !isUuid(group)) {
                return { error: "group_id must be a uuid" };
            }
            if (ids === null && group === null) {
                return { error: "entry_ids or group_id is required" };
            }
            return {
                name: "agent_undo",
                args: { ...user, p_entry_ids: ids, p_group_id: group },
            };
        }
        case "day_summary": {
            if (!isDate(body.date)) return { error: "date must be YYYY-MM-DD" };
            return {
                name: "agent_day_summary",
                args: { ...user, p_log_date: body.date },
            };
        }
        default:
            return {
                error: `operation must be one of ${OPERATIONS.join(", ")}`,
            };
    }
}

/** Canonical JSON (sorted keys) so request hashing ignores key order. */
function canonical(value: unknown): string {
    if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
    if (value !== null && typeof value === "object") {
        const entries = Object.entries(value as Body)
            .filter(([, v]) => v !== undefined)
            .sort(([a], [b]) => a.localeCompare(b))
            .map(([k, v]) => `${JSON.stringify(k)}:${canonical(v)}`);
        return `{${entries.join(",")}}`;
    }
    return JSON.stringify(value) ?? "null";
}

export function createAgentHandler(
    deps: AgentDeps,
): (req: Request) => Promise<Response> {
    return async (req: Request): Promise<Response> => {
        if (req.method !== "POST") return methodNotAllowed("POST");

        const token = bearerToken(req);
        if (!token || !token.startsWith("af_agent_")) {
            return errorResponse(
                "UNAUTHORIZED",
                "Missing or invalid agent token",
            );
        }

        let identity: AgentIdentity | null;
        try {
            identity = await deps.authenticate(token);
        } catch (err) {
            console.error(
                "agent: auth failed",
                err instanceof Error ? err.name : "unknown",
            );
            return errorResponse(
                "INTERNAL",
                "Could not verify the agent token",
            );
        }
        if (!identity) {
            return errorResponse(
                "UNAUTHORIZED",
                "Agent token is invalid, revoked or expired",
            );
        }

        const declaredLength = Number(req.headers.get("content-length"));
        if (
            Number.isFinite(declaredLength) && declaredLength > MAX_BODY_BYTES
        ) {
            return errorResponse("PAYLOAD_TOO_LARGE", "Request body too large");
        }
        const raw = await req.text();
        if (new TextEncoder().encode(raw).length > MAX_BODY_BYTES) {
            return errorResponse("PAYLOAD_TOO_LARGE", "Request body too large");
        }
        let body: Body;
        try {
            const parsed: unknown = JSON.parse(raw);
            if (
                parsed === null || typeof parsed !== "object" ||
                Array.isArray(parsed)
            ) {
                return invalid("body must be a JSON object");
            }
            body = parsed as Body;
        } catch {
            return invalid("body must be valid JSON");
        }

        const operation = body.operation;
        if (typeof operation !== "string" || !OPERATIONS.includes(operation)) {
            return invalid(`operation must be one of ${OPERATIONS.join(", ")}`);
        }
        if (!identity.scopes.includes(SCOPES[operation])) {
            return errorResponse(
                "FORBIDDEN",
                `Agent token lacks the ${SCOPES[operation]} scope`,
            );
        }

        const call = rpcCall(identity, operation, body);
        if ("error" in call) return invalid(call.error);

        try {
            if (
                await deps.recentOperationCount(identity.tokenId) >=
                    RATE_LIMIT_PER_MINUTE
            ) {
                return errorResponse(
                    "QUOTA_EXCEEDED",
                    "Too many agent operations; retry in a minute",
                );
            }

            if (!MUTATIONS.has(operation)) {
                const result = await deps.rpc(call.name, call.args);
                await deps.recordAudit(identity, operation);
                return jsonResponse(200, { operation, result });
            }

            const key = body.idempotency_key;
            if (
                typeof key !== "string" || key.length < 8 || key.length > 128
            ) {
                return invalid(
                    "idempotency_key (8-128 characters) is required for mutations",
                );
            }
            const { idempotency_key: _ignored, ...rest } = body;
            const requestHash = await sha256Hex(canonical(rest));
            const { p_user_id: _user, ...args } = call.args;
            const envelope = await deps.rpc("agent_mutate", {
                p_user_id: identity.userId,
                p_token_id: identity.tokenId,
                p_operation: operation,
                p_idempotency_key: key,
                p_request_hash: requestHash,
                p_args: args,
            }) as { result: unknown; idempotent_replay: boolean };
            return jsonResponse(200, {
                operation,
                result: envelope.result,
                ...(envelope.idempotent_replay
                    ? { idempotent_replay: true }
                    : {}),
            });
        } catch (err) {
            if (err instanceof AgentRpcError) {
                return errorResponse(
                    err.status === 404
                        ? "FOOD_NOT_FOUND"
                        : err.status === 409
                        ? "CONFLICT"
                        : "INVALID_INPUT",
                    err.message,
                    { status: err.status },
                );
            }
            console.error(
                "agent: operation failed",
                operation,
                err instanceof Error ? err.name : "unknown",
            );
            return errorResponse("INTERNAL", "Agent operation failed");
        }
    };
}
