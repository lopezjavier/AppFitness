package io.github.lopezjavier.appfitness.domain.usecase

import io.github.lopezjavier.appfitness.domain.repository.CoachReviewRepository
import kotlinx.datetime.LocalDate

/**
 * Recomputes the accepted plan's outcomes in place when they are stale (deterministic, no model); true when they
 * were refreshed, so the caller re-reads the plan.
 */
class RefreshCurrentOutcomesUseCase(private val repository: CoachReviewRepository) {
    suspend operator fun invoke(today: LocalDate): Result<Boolean> = repository.refreshCurrentOutcomes(today)
}
