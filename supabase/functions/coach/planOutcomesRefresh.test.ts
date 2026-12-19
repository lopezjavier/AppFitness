// T-335: the model-free plan_outcomes_refresh. `next` stores one proposed plan with outcomes rebuilt from the
// current weight and the accepted plan's stored rate; `current` asks the RPC to rewrite the accepted plan's stale
// outcomes in place. Neither touches the stored nutrition.
import { assert, assertEquals } from "jsr:@std/assert@1.0.19";
import type { AcceptedPlanState, OutcomesRefreshRow } from "./context.ts";
import { type CoachDeps, createCoachHandler } from "./handler.ts";
import { computeNutrition } from "./nutritionRules.ts";
import { parseInput } from "./planOutcomesRefresh.ts";

const NOW = new Date("2026-10-30T12:00:00Z");
const TODAY = "2026-10-30";

// Stored at 80 kg with a -0.4 kg/week cut rate; the summary weight has since moved to 82 kg.
const storedNutrition = () =>
    computeNutrition({
        intention: "fat_loss",
        sex: "male",
        weightKg: 80,
        expenditureKcal: 2600,
        expenditureSource: "formula",
        experience: "intermediate",
    });

const acceptedOf = (o: Partial<AcceptedPlanState> = {}): AcceptedPlanState => ({
    plan_id: "plan-accepted",
    intention: "fat_loss",
    nutrition: storedNutrition(),
    outcomes: [],
    block_start: "2026-10-02",
    training_start: "2026-10-16",
    block_weeks: 4,
    folder_id: "folder-1",
    ...o,
});

const summaryOf = (weight: unknown = 82) => ({
    profile: { sex: "male", weight_kg: weight, age: 30, height_cm: 178 },
    main_lifts: [],
});

function setup(
    o: {
        summary?: unknown;
        accepted?: AcceptedPlanState | null;
        refreshed?: boolean;
    } = {},
) {
    const applied: OutcomesRefreshRow[] = [];
    const summary = o.summary ?? summaryOf();
    const deps: CoachDeps = {
        authenticate: (t) => Promise.resolve(t === "good" ? "user-1" : null),
        loadContext: () => Promise.resolve(summary),
        loadInputs: () => Promise.reject(new Error("unexpected loadInputs")),
        savePlan: () => Promise.reject(new Error("unexpected savePlan")),
        loadCatalog: () => Promise.reject(new Error("unexpected loadCatalog")),
        loadPlan: () => Promise.reject(new Error("unexpected loadPlan")),
        attachBlock: () => Promise.reject(new Error("unexpected attachBlock")),
        loadPhaseHistory: () =>
            Promise.reject(new Error("unexpected loadPhaseHistory")),
        updatePlanOptions: () =>
            Promise.reject(new Error("unexpected updatePlanOptions")),
        setDietBreak: () =>
            Promise.reject(new Error("unexpected setDietBreak")),
        loadReview: () => Promise.reject(new Error("unexpected loadReview")),
        applyPhaseChange: () =>
            Promise.reject(new Error("unexpected applyPhaseChange")),
        applyGoalSwitch: () =>
            Promise.reject(new Error("unexpected applyGoalSwitch")),
        loadAcceptedPlan: () =>
            Promise.resolve(
                o.accepted === undefined ? acceptedOf() : o.accepted,
            ),
        applyOutcomesRefresh: (_t, row) => {
            applied.push(row);
            return Promise.resolve(
                row.target === "next" ? { plan_id: "plan-new" } : {
                    plan_id: "plan-accepted",
                    refreshed: o.refreshed ?? true,
                },
            );
        },
        now: () => NOW,
    };
    return { handler: createCoachHandler(deps), applied };
}

const post = (input: unknown, token: string | null = "good") =>
    new Request("http://x/coach", {
        method: "POST",
        headers: token ? { authorization: `Bearer ${token}` } : {},
        body: JSON.stringify({ kind: "plan_outcomes_refresh", input }),
    });

const bodyOf = async (res: Response) => {
    const text = await res.text();
    const m = text.match(/event: delta\ndata: (.*)\n\n/);
    assert(m, `a delta frame in: ${text}`);
    return JSON.parse(JSON.parse(m![1]).text);
};

Deno.test("parseInput accepts exactly { today, target }", () => {
    assertEquals(parseInput({ today: TODAY, target: "next" }), {
        today: TODAY,
        target: "next",
    });
    assertEquals(parseInput({ today: TODAY, target: "current" }), {
        today: TODAY,
        target: "current",
    });
});

Deno.test("parseInput refuses missing, extra and malformed fields", () => {
    const bads: unknown[] = [
        null,
        [],
        {},
        { today: TODAY },
        { target: "next" },
        { today: TODAY, target: "next", extra: 1 },
        { today: TODAY, target: "later" },
        { today: TODAY, target: null },
        { today: "2026-02-31", target: "next" },
        { today: 20261030, target: "current" },
    ];
    for (const bad of bads) {
        let code = "";
        try {
            parseInput(bad);
        } catch (e) {
            code = (e as { code?: string }).code ?? "other";
        }
        assertEquals(code, "INVALID_INPUT", JSON.stringify(bad));
    }
});

Deno.test("next rebuilds the outcomes from the current weight and the stored rate", async () => {
    const t = setup();
    const res = await t.handler(post({ today: TODAY, target: "next" }));
    assertEquals(res.status, 200);
    const body = await bodyOf(res);
    assertEquals(body.plan_id, "plan-new");
    assertEquals(body.outcomes.length, 1);
    const [weight] = body.outcomes;
    assertEquals(weight.kind, "weight");
    // Current 82 kg plus the stored -0.4 kg/week over the 4 block weeks, not the frozen 80 kg basis.
    assertEquals(weight.target_value, 80.4);
    assertEquals(weight.deadline, "2026-11-27"); // today + 28
    assertEquals(weight.basis.weight_kg, 82);
    assertEquals(weight.basis.block_weeks, 4);
    assertEquals(t.applied.length, 1);
    const row = t.applied[0];
    assertEquals(row.today, TODAY);
    assertEquals(row.target, "next");
    assertEquals(row.outcomes, body.outcomes);
    assertEquals(row.method.model, null);
    assertEquals(row.method.attempts, 0);
    assertEquals(row.method.cost_eur, 0);
    assertEquals(row.inputSummary, summaryOf());
});

Deno.test("current projects over the remaining weeks to the block end", async () => {
    // Training started 2026-10-16, two weeks before today: 2 of the 4 weeks remain.
    const t = setup();
    const res = await t.handler(post({ today: TODAY, target: "current" }));
    assertEquals(res.status, 200);
    const body = await bodyOf(res);
    assertEquals(body.plan_id, "plan-accepted");
    assertEquals(body.refreshed, true);
    const [weight] = body.outcomes;
    assertEquals(weight.target_value, 81.2); // 82 - 0.4 x 2 remaining weeks
    assertEquals(weight.deadline, "2026-11-13"); // training_start + 28
    assertEquals(weight.basis.block_weeks, 2);
    // The reason names the horizon the target was priced over, not the full block.
    assertEquals(
        weight.reason,
        "Perdiendo unos 0,4 kg por semana, en 2 semanas llegarías a 81,2 kg.",
    );
    assertEquals(t.applied[0].target, "current");
});

Deno.test("current falls back to block_start and clamps the remaining weeks", async () => {
    const t = setup({
        accepted: acceptedOf({
            training_start: null,
            block_start: "2026-09-25", // five weeks before today: past the block
        }),
        refreshed: false,
    });
    const res = await t.handler(post({ today: TODAY, target: "current" }));
    assertEquals(res.status, 200);
    const body = await bodyOf(res);
    assertEquals(body.refreshed, false);
    const [weight] = body.outcomes;
    assertEquals(weight.target_value, 81.6); // clamped to 1 remaining week
    assertEquals(
        weight.reason,
        "Perdiendo unos 0,4 kg por semana, en 1 semana llegarías a 81,6 kg.",
    );
    assertEquals(weight.deadline, "2026-10-23"); // block_start + 28
});

Deno.test("without an accepted plan with a saved block it is INVALID_INPUT and nothing is stored", async () => {
    for (
        const accepted of [null, acceptedOf({ folder_id: null })]
    ) {
        const t = setup({ accepted });
        const res = await t.handler(post({ today: TODAY, target: "next" }));
        assertEquals(res.status, 400);
        assertEquals((await res.json()).error.code, "INVALID_INPUT");
        assertEquals(t.applied.length, 0);
    }
});

Deno.test("a missing or implausible current weight is coach_missing_data [weight]", async () => {
    for (const weight of [null, "82", 0, 500]) {
        const t = setup({ summary: summaryOf(weight) });
        const res = await t.handler(post({ today: TODAY, target: "next" }));
        assertEquals(res.status, 422, JSON.stringify(weight));
        const error = (await res.json()).error;
        assertEquals(error.code, "coach_missing_data");
        assertEquals(error.missing, ["weight"]);
        assertEquals(t.applied.length, 0);
    }
});
