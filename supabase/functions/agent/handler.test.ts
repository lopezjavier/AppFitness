import { assertEquals, assertFalse } from "jsr:@std/assert@1.0.19";
import {
    type AgentDeps,
    type AgentIdentity,
    AgentRpcError,
    createAgentHandler,
} from "./handler.ts";

const URL_BASE = "http://localhost/functions/v1/agent";
const USER = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";
const FOOD = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const TEMPLATE = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const ALL_SCOPES = ["food:search", "food:log", "food:undo", "food:summary"];

type Claim = { hash: string; response: unknown };

/** In-memory deps: token table, idempotency store and a recording rpc. */
function makeDeps(overrides: Partial<AgentDeps> = {}) {
    const tokens = new Map<string, AgentIdentity>([
        ["af_agent_good", {
            userId: USER,
            tokenId: "tok-1",
            scopes: ALL_SCOPES,
        }],
        ["af_agent_readonly", {
            userId: USER,
            tokenId: "tok-2",
            scopes: ["food:search"],
        }],
        ["af_agent_other", {
            userId: OTHER,
            tokenId: "tok-3",
            scopes: ALL_SCOPES,
        }],
    ]);
    const claims = new Map<string, Claim>();
    const rpcCalls: { name: string; args: Record<string, unknown> }[] = [];
    const audits: string[] = [];
    const deps: AgentDeps = {
        authenticate: (token) => Promise.resolve(tokens.get(token) ?? null),
        recentOperationCount: () => Promise.resolve(0),
        recordAudit: (_identity, operation) => {
            audits.push(operation);
            return Promise.resolve();
        },
        rpc: (name, args) => {
            rpcCalls.push({ name, args });
            if (name !== "agent_mutate") {
                return Promise.resolve({ ok: true, rpc: name });
            }
            // Fake of the atomic SQL agent_mutate: claim + mutation + stored
            // response happen together, so a replay never re-runs and a
            // conflict is the only 409. The real guarantee is pgTAP-tested.
            const id =
                `${args.p_user_id}:${args.p_operation}:${args.p_idempotency_key}`;
            const existing = claims.get(id);
            if (existing) {
                if (existing.hash !== args.p_request_hash) {
                    return Promise.reject(
                        new AgentRpcError(
                            409,
                            "idempotency_key was already used with a different request",
                        ),
                    );
                }
                return Promise.resolve({
                    result: existing.response,
                    idempotent_replay: true,
                });
            }
            const result = { ok: true, rpc: args.p_operation };
            claims.set(id, {
                hash: args.p_request_hash as string,
                response: result,
            });
            return Promise.resolve({ result, idempotent_replay: false });
        },
        ...overrides,
    };
    return { handler: createAgentHandler(deps), rpcCalls, audits, claims };
}

const post = (body: unknown, token = "af_agent_good") =>
    new Request(URL_BASE, {
        method: "POST",
        headers: { authorization: `Bearer ${token}` },
        body: JSON.stringify(body),
    });

const logFood = {
    operation: "log_food",
    food_id: FOOD,
    date: "2027-02-07",
    meal_slot_code: "breakfast",
    amount: 80,
    portion_label: "1 tostada",
    idempotency_key: "voice-2027-02-07-breakfast-1",
};

Deno.test("missing or non-PAT token returns 401", async () => {
    const { handler } = makeDeps();
    for (
        const req of [
            new Request(URL_BASE, { method: "POST", body: "{}" }),
            post({ operation: "search", query: "tostada" }, "eyJ.session.jwt"),
            post({ operation: "search", query: "tostada" }, "af_agent_revoked"),
        ]
    ) {
        const res = await handler(req);
        assertEquals(res.status, 401);
        await res.body?.cancel();
    }
});

Deno.test("GET returns 405", async () => {
    const { handler } = makeDeps();
    const res = await handler(new Request(URL_BASE));
    assertEquals(res.status, 405);
    await res.body?.cancel();
});

Deno.test("search derives the user from the token and audits the read", async () => {
    const { handler, rpcCalls, audits } = makeDeps();
    const res = await handler(post({
        operation: "search",
        query: "tostada con aguacate",
        user_id: OTHER, // must be ignored
    }));
    assertEquals(res.status, 200);
    assertEquals(rpcCalls.length, 1);
    assertEquals(rpcCalls[0].name, "agent_search_candidates");
    assertEquals(rpcCalls[0].args.p_user_id, USER);
    assertEquals(audits, ["search"]);
    await res.body?.cancel();
});

Deno.test("a token without the log scope cannot log food", async () => {
    const { handler, rpcCalls } = makeDeps();
    const res = await handler(post(logFood, "af_agent_readonly"));
    assertEquals(res.status, 403);
    assertEquals((await res.json()).error.code, "FORBIDDEN");
    assertEquals(rpcCalls.length, 0);
});

Deno.test("log_food goes through agent_mutate with validated args", async () => {
    const { handler, rpcCalls } = makeDeps();
    const res = await handler(post(logFood));
    assertEquals(res.status, 200);
    assertEquals(rpcCalls[0].name, "agent_mutate");
    assertEquals(rpcCalls[0].args.p_user_id, USER);
    assertEquals(rpcCalls[0].args.p_operation, "log_food");
    assertEquals(rpcCalls[0].args.p_idempotency_key, logFood.idempotency_key);
    assertEquals(rpcCalls[0].args.p_args, {
        p_food_id: FOOD,
        p_log_date: "2027-02-07",
        p_meal_slot_id: null,
        p_meal_slot_code: "breakfast",
        p_meal_slot_label: null,
        p_amount: 80,
        p_portion_label: "1 tostada",
        p_cooking_method: "raw",
    });
    await res.body?.cancel();
});

Deno.test("log_comida without a meal slot lets SQL fall back to the comida slot", async () => {
    const { handler, rpcCalls } = makeDeps();
    const res = await handler(post({
        operation: "log_comida",
        template_id: TEMPLATE,
        date: "2027-02-07",
        idempotency_key: "voice-comida-1",
    }));
    assertEquals(res.status, 200);
    assertEquals(
        (rpcCalls[0].args.p_args as Record<string, unknown>).p_meal_slot_code,
        null,
    );
    await res.body?.cancel();
});

Deno.test("mutations require an idempotency key", async () => {
    const { handler, rpcCalls } = makeDeps();
    const { idempotency_key: _dropped, ...withoutKey } = logFood;
    const res = await handler(post(withoutKey));
    assertEquals(res.status, 400);
    assertEquals(rpcCalls.length, 0);
    await res.body?.cancel();
});

Deno.test("idempotent replay returns the stored response without re-running", async () => {
    const { handler, rpcCalls } = makeDeps();
    const first = await handler(post(logFood));
    assertEquals(first.status, 200);
    await first.body?.cancel();
    const second = await handler(post(logFood));
    assertEquals(second.status, 200);
    const body = await second.json();
    assertEquals(body.idempotent_replay, true);
    // Both requests reach agent_mutate; SQL replays instead of re-running.
    assertEquals(rpcCalls.length, 2);
});

Deno.test("same idempotency key with a different request is a 409", async () => {
    const { handler, rpcCalls } = makeDeps();
    await (await handler(post(logFood))).body?.cancel();
    const res = await handler(post({ ...logFood, amount: 120 }));
    assertEquals(res.status, 409);
    assertEquals(rpcCalls.length, 2);
    await res.body?.cancel();
});

Deno.test("idempotency keys are isolated per user", async () => {
    const { handler, rpcCalls } = makeDeps();
    await (await handler(post(logFood))).body?.cancel();
    const res = await handler(post(logFood, "af_agent_other"));
    assertEquals(res.status, 200);
    assertEquals(rpcCalls.length, 2);
    assertEquals(rpcCalls[1].args.p_user_id, OTHER);
    await res.body?.cancel();
});

Deno.test("a failed mutation stores no claim, so it can be retried", async () => {
    let fail = true;
    const { handler } = makeDeps({
        rpc: () => {
            if (fail) {
                return Promise.reject(new AgentRpcError(404, "food not found"));
            }
            return Promise.resolve({
                result: { ok: true },
                idempotent_replay: false,
            });
        },
    });
    const first = await handler(post(logFood));
    assertEquals(first.status, 404);
    await first.body?.cancel();
    fail = false;
    const second = await handler(post(logFood));
    assertEquals(second.status, 200);
    await second.body?.cancel();
});

Deno.test("undo requires entry_ids or group_id", async () => {
    const { handler } = makeDeps();
    const res = await handler(post({
        operation: "undo",
        idempotency_key: "voice-undo-1",
    }));
    assertEquals(res.status, 400);
    await res.body?.cancel();
});

Deno.test("validation rejects bad dates, amounts and operations", async () => {
    const { handler, rpcCalls } = makeDeps();
    for (
        const body of [
            { ...logFood, date: "2027-02-30" },
            { ...logFood, amount: 0 },
            { ...logFood, amount: 5001 },
            { ...logFood, meal_slot_code: "brunch" },
            { operation: "delete_account" },
            { operation: "search", query: "x" },
        ]
    ) {
        const res = await handler(post(body));
        assertEquals(res.status, 400, JSON.stringify(body));
        await res.body?.cancel();
    }
    assertEquals(rpcCalls.length, 0);
});

Deno.test("rate limit returns 429 before running the operation", async () => {
    const { handler, rpcCalls } = makeDeps({
        recentOperationCount: () => Promise.resolve(60),
    });
    const res = await handler(post({ operation: "search", query: "tostada" }));
    assertEquals(res.status, 429);
    assertEquals(rpcCalls.length, 0);
    await res.body?.cancel();
});

Deno.test("errors never echo the token", async () => {
    const { handler } = makeDeps();
    const res = await handler(post({ operation: "nope" }));
    const text = await res.text();
    assertFalse(text.includes("af_agent_good"));
});

Deno.test("responses contain no email and no user_id", async () => {
    const { handler } = makeDeps({
        rpc: () =>
            Promise.resolve({
                result: {
                    entry: {
                        id: FOOD,
                        food_name: "Pan de masa madre",
                        kcal: 207.2,
                    },
                },
                idempotent_replay: false,
            }),
    });
    const res = await handler(post({ ...logFood, user_id: OTHER }));
    assertEquals(res.status, 200);
    const text = await res.text();
    assertFalse(text.includes("user_id"));
    assertFalse(text.includes(USER));
    assertFalse(text.includes("@"));
});
