package io.github.lopezjavier.appfitness.feature.trainer

import io.github.lopezjavier.appfitness.domain.model.CoachDerivedValues
import io.github.lopezjavier.appfitness.domain.model.CoachIntake

/** What the user told the coach in "Para conocerte", shown in "Tus datos" and "Antes de empezar" (provisional). */
data class IntakeSummary(
    val trainingYears: Double? = null,
    val maintenanceKcal: Int? = null,
    /** Rule B (planning/07 section 2, ADR-109): follows the derived experience, see [of]. */
    val trainingYearsProvisional: Boolean = true,
    /** Rule B (planning/07 section 2, ADR-109): turns off once the adaptive expenditure uses the trend, see [of]. */
    val maintenanceProvisional: Boolean = true,
) {
    val isEmpty: Boolean get() = trainingYears == null && maintenanceKcal == null

    /** A stated value reads "Provisional" until real data takes over (US-68); an empty row reads "Sin indicar". */
    fun isProvisional(kind: IntakeRowKind): Boolean = when (kind) {
        IntakeRowKind.TrainingYears -> trainingYears != null && trainingYearsProvisional
        IntakeRowKind.Maintenance -> maintenanceKcal != null && maintenanceProvisional
    }

    /**
     * The just-saved values over this summary, keeping its provisional flags: the refresh that follows every save
     * recomputes them from the derived values, so they must not reset to provisional in between.
     */
    fun updatedWith(saved: CoachIntake): IntakeSummary =
        copy(trainingYears = saved.trainingYears, maintenanceKcal = saved.knownMaintenanceKcal)

    companion object {
        /**
         * Rule B: the years chip follows the derived experience, which stops being provisional when the training
         * history reaches the stated class or the experience was confirmed. The maintenance chip turns off when
         * the adaptive expenditure uses the weight trend (`slope_used`), not when the expenditure is confirmed.
         * Without derived values both stated values stay provisional, as before.
         */
        fun of(intake: CoachIntake?, derived: CoachDerivedValues? = null) = IntakeSummary(
            trainingYears = intake?.trainingYears,
            maintenanceKcal = intake?.knownMaintenanceKcal,
            trainingYearsProvisional = derived?.experience?.provisional ?: true,
            maintenanceProvisional = derived?.totalExpenditure?.slopeUsed != true,
        )
    }
}

/**
 * The intake rows, each opening its own editor sheet (R-55). A block reads only [TrainingYears].
 */
enum class IntakeRowKind { TrainingYears, Maintenance }
