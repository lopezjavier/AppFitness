package io.github.lopezjavier.appfitness.domain.usecase

import io.github.lopezjavier.appfitness.domain.repository.CoachReviewRepository
import kotlinx.datetime.LocalDate

/**
 * Builds the proposed vehicle plan of a new block without a goal change, with outcomes recomputed for the next
 * block (deterministic, no model); nothing else changes until the save. Returns the plan id.
 */
class PreviewOutcomesRefreshUseCase(private val repository: CoachReviewRepository) {
    suspend operator fun invoke(today: LocalDate): Result<String> = repository.previewOutcomesRefresh(today)
}
