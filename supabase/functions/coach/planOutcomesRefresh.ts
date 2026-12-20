// Kind `plan_outcomes_refresh` (T-335): rebuilds the outcomes of a block whose goal did not change, instead of
// cloning the previous block's frozen outcomes (coach_begin_next_block). The figures come from the same pure rules
// as `plan_nutrition` (buildCandidates/buildOutcomes, no model call), anchored on the current weight and on the
// accepted plan's stored nutrition (its rate, phase and intention are kept as they are; a changed saved intention
// is the goal switch, not this). `next` stores one proposed plan through propose_outcomes_refresh (the vehicle of
// the new block, like propose_goal_switch); `current` rewrites the accepted plan's stale outcomes in place through
// refresh_accepted_plan_outcomes, which itself decides whether they are stale.
import {
    CoachInputError,
    type OutcomesRefreshTarget,
    type PrepareContext,
    type Prepared,
} from "./context.ts";
import { buildCandidates, type CandidateSummary } from "./outcomes.ts";
import { buildOutcomes } from "./outcomeTemplates.ts";
import { parseToday, WEIGHT_BOUNDS } from "./planNutrition.ts";
import { CONSTANTS_VERSION } from "./schemas.ts";
import { isRecord } from "./validators.ts";

export type OutcomesRefreshRequest = {
    today: string;
    target: OutcomesRefreshTarget;
};

/** `{ today, target }` and nothing else; target is "next" or "current". */
export function parseInput(input: unknown): OutcomesRefreshRequest {
    if (
        !isRecord(input) || Object.keys(input).length !== 2 ||
        !("today" in input) || !("target" in input)
    ) {
        throw new CoachInputError(
            "INVALID_INPUT",
            "Input must be { today, target }",
        );
    }
    if (input.target !== "next" && input.target !== "current") {
        throw new CoachInputError(
            "INVALID_INPUT",
            'target must be "next" or "current"',
        );
    }
    return { today: parseToday(input.today), target: input.target };
}

const DAY_MS = 24 * 60 * 60 * 1000;

export function prepare(
    input: unknown,
    ctx: PrepareContext,
): Promise<Prepared> {
    return prepareAsync(input, ctx);
}

async function prepareAsync(
    input: unknown,
    ctx: PrepareContext,
): Promise<Prepared> {
    const { today, target } = parseInput(input);
    const summary = await ctx.loadContext(today);
    const accepted = await ctx.loadAcceptedPlan();
    if (!accepted || !accepted.folder_id) {
        throw new CoachInputError(
            "INVALID_INPUT",
            "No accepted plan with a saved block",
        );
    }
    const profile = isRecord(summary) && isRecord(summary.profile)
        ? summary.profile
        : {};
    const weightKg = typeof profile.weight_kg === "number" &&
            Number.isFinite(profile.weight_kg)
        ? profile.weight_kg
        : null;
    if (
        weightKg === null || weightKg < WEIGHT_BOUNDS[0] ||
        weightKg > WEIGHT_BOUNDS[1]
    ) {
        throw new CoachInputError(
            "coach_missing_data",
            "Required data is missing",
            ["weight"],
        );
    }
    // The stored rate/phase/intention stay; only the weight the outcomes project from is today's.
    const nutrition = { ...accepted.nutrition, weight_kg: weightKg };
    const blockWeeks = accepted.block_weeks || 4;
    let start: string;
    let weeks: number;
    if (target === "next") {
        start = today;
        weeks = blockWeeks;
    } else {
        start = parseToday(accepted.training_start || accepted.block_start);
        const elapsedWeeks = Math.floor(
            (Date.parse(`${today}T00:00:00Z`) -
                Date.parse(`${start}T00:00:00Z`)) / (7 * DAY_MS),
        );
        weeks = Math.min(blockWeeks, Math.max(1, blockWeeks - elapsedWeeks));
    }
    const outcomes = buildOutcomes(
        buildCandidates(
            (isRecord(summary) ? summary : {}) as CandidateSummary,
            nutrition,
            start,
            weeks,
        ),
        start,
    );

    return {
        finalize: async () => {
            const saved = await ctx.applyOutcomesRefresh({
                today,
                target,
                outcomes,
                method: {
                    model: null,
                    attempts: 0,
                    cost_eur: 0,
                    constants_version: CONSTANTS_VERSION,
                },
                inputSummary: summary,
            });
            return target === "next" ? { plan_id: saved.plan_id, outcomes } : {
                plan_id: saved.plan_id,
                refreshed: saved.refreshed ?? false,
                outcomes,
            };
        },
    };
}
