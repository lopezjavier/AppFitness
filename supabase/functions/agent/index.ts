// Entrypoint of the `agent` Edge Function (T-333, ADR-115).
// verify_jwt = false in config.toml: callers present a scoped personal access token
// (af_agent_...), not a Supabase session JWT, so this function authenticates itself.
// The secret key stays server-side; the user id is derived from the token row and every
// agent_* SQL function re-checks ownership. Mutation idempotency is atomic in SQL
// (agent_mutate); this file only wires auth, the rate-limit/audit reads and RPC errors.
// Serves unconditionally: tests import handler.ts, never this file.
import { adminClient } from "../_shared/food-store.ts";
import { sha256Hex } from "../_shared/hash.ts";
import {
    type AgentIdentity,
    AgentRpcError,
    createAgentHandler,
} from "./handler.ts";

// One secret-key client for the life of the isolate, reused by every request
// (it is stateless: no session is persisted or refreshed).
const db = adminClient();

async function authenticate(token: string): Promise<AgentIdentity | null> {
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
        const { count, error } = await db
            .from("agent_audit_log")
            .select("id", { count: "exact", head: true })
            .eq("token_id", tokenId)
            .gte("created_at", since);
        if (error) throw new Error(`agent rate check failed: ${error.code}`);
        return count ?? 0;
    },

    async recordAudit(identity, operation) {
        const { error } = await db.from("agent_audit_log").insert({
            user_id: identity.userId,
            token_id: identity.tokenId,
            operation,
        });
        if (error) throw new Error(`agent audit failed: ${error.code}`);
    },

    async rpc(name, args) {
        const { data, error } = await db.rpc(name, args);
        if (!error) return data;
        // SQLSTATEs raised by the agent_* functions: P0002 not found,
        // 22023/22P02 invalid input, 23505 idempotency conflict.
        if (error.code === "P0002") throw new AgentRpcError(404, error.message);
        if (error.code === "22023" || error.code === "22P02") {
            throw new AgentRpcError(400, error.message);
        }
        if (error.code === "23505") throw new AgentRpcError(409, error.message);
        throw new Error(`agent rpc ${name} failed: ${error.code}`);
    },
}));
