// Entrypoint of the `agent` Edge Function (T-333, ADR-115).
// verify_jwt = false in config.toml: callers present a scoped personal access token
// (af_agent_...), not a Supabase session JWT, so this function authenticates itself.
// The secret key stays server-side; the user id is derived from the token row and every
// agent_* SQL function re-checks ownership. See handler.ts for the contract.
// Serves unconditionally: tests import handler.ts, never this file.
import { adminClient } from "../_shared/food-store.ts";
import {
    type AgentIdentity,
    AgentRpcError,
    createAgentHandler,
    type IdempotencyClaim,
} from "./handler.ts";

async function sha256Hex(text: string): Promise<string> {
    const digest = await crypto.subtle.digest(
        "SHA-256",
        new TextEncoder().encode(text),
    );
    return [...new Uint8Array(digest)]
        .map((b) => b.toString(16).padStart(2, "0"))
        .join("");
}

async function authenticate(token: string): Promise<AgentIdentity | null> {
    const db = adminClient();
    const { data, error } = await db
        .from("agent_tokens")
        .select("id,user_id,scopes,expires_at,revoked_at")
        .eq("token_hash", await sha256Hex(token))
        .maybeSingle();
    if (error) throw new Error(`agent token lookup failed: ${error.code}`);
    if (!data || data.revoked_at !== null) return null;
    if (data.expires_at !== null && new Date(data.expires_at) <= new Date()) {
        return null;
    }
    await db.from("agent_tokens")
        .update({ last_used_at: new Date().toISOString() })
        .eq("id", data.id);
    return { userId: data.user_id, tokenId: data.id, scopes: data.scopes };
}

Deno.serve(createAgentHandler({
    authenticate,

    async recentOperationCount(tokenId) {
        const since = new Date(Date.now() - 60_000).toISOString();
        const { count, error } = await adminClient()
            .from("agent_audit_log")
            .select("id", { count: "exact", head: true })
            .eq("token_id", tokenId)
            .gte("created_at", since);
        if (error) throw new Error(`agent rate check failed: ${error.code}`);
        return count ?? 0;
    },

    async recordAudit(identity, operation) {
        const { error } = await adminClient().from("agent_audit_log").insert({
            user_id: identity.userId,
            token_id: identity.tokenId,
            operation,
        });
        if (error) throw new Error(`agent audit failed: ${error.code}`);
    },

    async claimIdempotency(identity, operation, key, requestHash) {
        const db = adminClient();
        const { error } = await db.from("agent_audit_log").insert({
            user_id: identity.userId,
            token_id: identity.tokenId,
            operation,
            idempotency_key: key,
            request_hash: requestHash,
        });
        if (!error) return { kind: "claimed" } as IdempotencyClaim;
        if (error.code !== "23505") {
            throw new Error(`agent idempotency claim failed: ${error.code}`);
        }
        const { data, error: readError } = await db
            .from("agent_audit_log")
            .select("request_hash,response")
            .eq("user_id", identity.userId)
            .eq("operation", operation)
            .eq("idempotency_key", key)
            .maybeSingle();
        if (readError || !data) {
            throw new Error("agent idempotency lookup failed");
        }
        if (data.request_hash !== requestHash) return { kind: "conflict" };
        if (data.response === null) return { kind: "in_progress" };
        return { kind: "replay", response: data.response };
    },

    async completeIdempotency(identity, operation, key, response) {
        const { error } = await adminClient()
            .from("agent_audit_log")
            .update({ response })
            .eq("user_id", identity.userId)
            .eq("operation", operation)
            .eq("idempotency_key", key);
        if (error) {
            throw new Error(`agent audit complete failed: ${error.code}`);
        }
    },

    async releaseIdempotency(identity, operation, key) {
        await adminClient()
            .from("agent_audit_log")
            .delete()
            .eq("user_id", identity.userId)
            .eq("operation", operation)
            .eq("idempotency_key", key)
            .is("response", null);
    },

    async rpc(name, args) {
        const { data, error } = await adminClient().rpc(name, args);
        if (!error) return data;
        // SQLSTATEs raised by the agent_* functions: P0002 not found, 22023 invalid input.
        if (error.code === "P0002") throw new AgentRpcError(404, error.message);
        if (error.code === "22023") throw new AgentRpcError(400, error.message);
        throw new Error(`agent rpc ${name} failed: ${error.code}`);
    },
}));
