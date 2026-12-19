package io.github.lopezjavier.appfitness.feature.trainer

import io.github.lopezjavier.appfitness.domain.model.CoachIntake
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class IntakeSummaryTest {
    private val stated = CoachIntake(trainingYears = 2.0, knownMaintenanceKcal = 2300)

    @Test
    fun withoutDerivedValues_statedValuesStayProvisional() {
        val summary = IntakeSummary.of(stated)

        assertTrue(summary.isProvisional(IntakeRowKind.TrainingYears))
        assertTrue(summary.isProvisional(IntakeRowKind.Maintenance))
    }

    @Test
    fun experienceNotProvisional_turnsOffOnlyTheYearsChip() {
        // coachValues(provisional = false): the history reached the stated class (or it was confirmed), but the
        // adaptive expenditure does not use the trend yet.
        val summary = IntakeSummary.of(stated, coachValues(provisional = false))

        assertFalse(summary.isProvisional(IntakeRowKind.TrainingYears))
        assertTrue(summary.isProvisional(IntakeRowKind.Maintenance))
    }

    @Test
    fun slopeUsed_turnsOffOnlyTheMaintenanceChip() {
        val base = coachValues(provisional = true)
        val derived = base.copy(totalExpenditure = base.totalExpenditure.copy(slopeUsed = true))

        val summary = IntakeSummary.of(stated, derived)

        assertTrue(summary.isProvisional(IntakeRowKind.TrainingYears))
        assertFalse(summary.isProvisional(IntakeRowKind.Maintenance))
    }

    @Test
    fun unstatedValues_areNeverProvisional() {
        val base = coachValues(provisional = true)
        val derived = base.copy(totalExpenditure = base.totalExpenditure.copy(slopeUsed = true))

        for (summary in listOf(IntakeSummary.of(null), IntakeSummary.of(CoachIntake(), derived))) {
            assertFalse(summary.isProvisional(IntakeRowKind.TrainingYears))
            assertFalse(summary.isProvisional(IntakeRowKind.Maintenance))
        }
    }

    @Test
    fun updatedWith_takesTheSavedValuesAndKeepsTheProvisionalFlags() {
        val summary = IntakeSummary(2.0, 2300, trainingYearsProvisional = false, maintenanceProvisional = false)

        val updated = summary.updatedWith(CoachIntake(trainingYears = 2.5, knownMaintenanceKcal = 2400))

        assertEquals(
            IntakeSummary(2.5, 2400, trainingYearsProvisional = false, maintenanceProvisional = false),
            updated,
        )
    }
}
