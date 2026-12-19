// Types shared by the handler and the kinds that prepare their own request (T-161).
import type { ErrorCode } from "../_shared/errors.ts";
import type {
    CatalogExercise,
    DietBreakWeek,
    Intention,
    Method,
    Nutrition,
    Outcome,
    PhaseHistory,
} from "./schemas.ts";

/** Row sent to propose_coach_plan. */
export type PlanRow = {
    blockStart: string;
    intention: Intention;
    nutrition: Nutrition;
    outcomes: Outcome[];
    method: Method;
    inputSummary: unknown;
};

export type SavedPlan = { plan_id: string; recommendation_id: string };

/** Row sent to attach_coach_block (T-163). */
export type BlockRow = {
    planId: string;
    training: unknown;
    sessions: unknown;
    method: Method;
    inputSummary: unknown;
};

export type AttachedBlock = { plan_id: string; session_ids: string[] };

/** The caller's plan a block is attached to; null when it is not theirs. */
export type PlanState = {
    status: string;
    training_saved: boolean;
    /** `nutrition.activity.cardio_min_week`; null/absent for a plan stored before T-181. */
    cardio_min_week?: number | null;
    /** The plan JSON and its phase column (T-187); absent in fakes of older kinds. */
    nutrition?: Nutrition | null;
    phase?: string | null;
};

/** Row sent to update_coach_plan_options (T-187). */
export type OptionsRow = {
    planId: string;
    nutrition: Nutrition;
    cutRatePct: number;
    dietBreak: boolean;
};

/** What update_coach_plan_options answers: the rewritten plan without the weight outcome. */
export type UpdatedPlan = {
    plan_id: string;
    nutrition: Nutrition;
    outcomes: Outcome[];
};

/** A block review of the caller with its plan's intention (T-233); null when it is not theirs. */
export type ReviewState = {
    phase_proposal: { to_phase?: string; reason?: string } | null;
    phase_decision: string | null;
    intention: string | null;
};

/** Row sent to accept_coach_phase (T-233). */
export type PhaseChangeRow = {
    reviewId: string;
    blockStart: string;
    nutrition: Nutrition;
    outcomes: Outcome[];
    method: Method;
    inputSummary: unknown;
};

/** What of accept_coach_phase the coach function needs back: the new proposed plan. */
export type PhaseChanged = { plan_id: string };

/** Row sent to propose_goal_switch (T-239). */
export type GoalSwitchRow = {
    today: string;
    nutrition: Nutrition;
    outcomes: Outcome[];
    method: Method;
    inputSummary: unknown;
};

/** What propose_goal_switch answers: the new proposed plan and the calories before and after. */
export type GoalSwitched = {
    plan_id: string;
    current_kcal: number | null;
    new_kcal: number;
    phase: string;
};

/** Row sent to set_coach_plan_diet_break (T-248): the week-4 figures, null when the break is turned off. */
export type DietBreakRow = {
    planId: string;
    dietBreak: boolean;
    week: DietBreakWeek | null;
};

/** What set_coach_plan_diet_break answers: the plan id and its nutrition with the new break. */
export type DietBreakSet = { plan_id: string; nutrition: Nutrition };

/** The caller's accepted plan (T-335); null when there is none. `folder_id` is null until its block is saved. */
export type AcceptedPlanState = {
    plan_id: string;
    intention: Intention;
    nutrition: Nutrition;
    outcomes: Outcome[];
    block_start: string;
    training_start: string | null;
    block_weeks: number;
    folder_id: string | null;
};

/** Which block an outcomes refresh targets (T-335): the next one, or the current accepted one in place. */
export type OutcomesRefreshTarget = "next" | "current";

/** Row sent to propose_outcomes_refresh (`next`) or refresh_accepted_plan_outcomes (`current`) (T-335). */
export type OutcomesRefreshRow = {
    today: string;
    target: OutcomesRefreshTarget;
    outcomes: Outcome[];
    method: Method;
    inputSummary: unknown;
};

/** What the outcomes-refresh RPCs answer: the plan written, and for `current` whether it was rewritten. */
export type OutcomesRefreshed = { plan_id: string; refreshed?: boolean };

/** What a kind needs from the outside world; built by the handler for the caller's token. */
export type PrepareContext = {
    /** The `coach_summary` of the caller (includes the derived estimates), read with their own token. */
    loadContext: (today: string) => Promise<unknown>;
    /** `coach_plan_inputs` of the caller: what a plan or a block reads and what is missing (see inputs.ts). */
    loadInputs: (kind: "plan" | "block", today: string) => Promise<unknown>;
    savePlan: (row: PlanRow) => Promise<SavedPlan>;
    /** The exercises the caller can use (catalogue and own custom ones), read with their own token. */
    loadCatalog: () => Promise<CatalogExercise[]>;
    /** Status of one of the caller's plans, or null when it does not exist for them. */
    loadPlan: (planId: string) => Promise<PlanState | null>;
    attachBlock: (row: BlockRow) => Promise<AttachedBlock>;
    /** Phase history of the caller (deficit weeks of the current cut), with their own token. */
    loadPhaseHistory: (today: string) => Promise<PhaseHistory>;
    /** Rewrites the options of a proposed cut through update_coach_plan_options, with the caller's own token. */
    updatePlanOptions: (row: OptionsRow) => Promise<UpdatedPlan>;
    /** Switches the diet break of an accepted cut through set_coach_plan_diet_break, with the caller's own token. */
    setDietBreak: (row: DietBreakRow) => Promise<DietBreakSet>;
    /** One of the caller's block reviews (T-233), read with their own token. */
    loadReview: (reviewId: string) => Promise<ReviewState | null>;
    /** Stores the accepted phase change through accept_coach_phase, with the caller's own token. */
    applyPhaseChange: (row: PhaseChangeRow) => Promise<PhaseChanged>;
    /** Stores the goal-switch proposal through propose_goal_switch, with the caller's own token (T-239). */
    applyGoalSwitch: (row: GoalSwitchRow) => Promise<GoalSwitched>;
    /** The caller's accepted plan, or null when there is none, read with their own token (T-335). */
    loadAcceptedPlan: () => Promise<AcceptedPlanState | null>;
    /** Stores refreshed outcomes through the T-335 RPC for the target, with the caller's own token. */
    applyOutcomesRefresh: (
        row: OutcomesRefreshRow,
    ) => Promise<OutcomesRefreshed>;
};

export type Prepared = {
    /** Runs after the checks: final checks, persistence, and the value sent to the client. */
    finalize: () => Promise<unknown>;
};

/** An error the client caused or can fix; answered as JSON before any model call. */
export class CoachInputError extends Error {
    constructor(
        readonly code: ErrorCode,
        message: string,
        /** Names of the missing fields (never values) for `coach_missing_data`. */
        readonly missing?: string[],
        /** Extra fields of the JSON error object (never personal data), e.g. the failures of a refused block. */
        readonly extra?: Record<string, unknown>,
    ) {
        super(message);
        this.name = "CoachInputError";
    }
}
