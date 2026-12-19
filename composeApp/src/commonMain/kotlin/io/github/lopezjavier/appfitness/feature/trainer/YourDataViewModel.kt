package io.github.lopezjavier.appfitness.feature.trainer

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import io.github.lopezjavier.appfitness.domain.AppError
import io.github.lopezjavier.appfitness.domain.appErrorOrNull
import io.github.lopezjavier.appfitness.domain.model.ActivityBasis
import io.github.lopezjavier.appfitness.domain.model.ActivityLevel
import io.github.lopezjavier.appfitness.domain.model.DerivedSource
import io.github.lopezjavier.appfitness.domain.model.ExperienceSource
import io.github.lopezjavier.appfitness.domain.model.PlanInputKey
import io.github.lopezjavier.appfitness.domain.model.PlanInputKind
import io.github.lopezjavier.appfitness.domain.model.PlanInputValue
import io.github.lopezjavier.appfitness.domain.port.Clock
import io.github.lopezjavier.appfitness.domain.repository.CoachIntakeRepository
import io.github.lopezjavier.appfitness.domain.repository.CoachRepository
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.datetime.LocalDate
import kotlinx.datetime.TimeZone
import kotlinx.datetime.toLocalDateTime
import kotlin.math.roundToInt

/**
 * "Tus datos": every input the coach reads, plan and block merged, grouped by origin. Read-only apart from the
 * activity-level sheet, which confirms the values with the picked level (as the old Trainer card did).
 */
@Suppress("TooManyFunctions") // One small handler per event.
class YourDataViewModel(
    private val coach: CoachRepository,
    private val intakeRepo: CoachIntakeRepository,
    private val clock: Clock,
    private val savedState: SavedStateHandle = SavedStateHandle(),
) : ViewModel() {
    private val _uiState = MutableStateFlow<YourDataUiState>(YourDataUiState.Loading)
    val uiState: StateFlow<YourDataUiState> = _uiState.asStateFlow()

    private val effectChannel = Channel<YourDataEffect>(Channel.BUFFERED)
    val effects = effectChannel.receiveAsFlow()

    private var loadJob: Job? = null
    private var handoverAcknowledged = false

    /** The years and maintenance sheets (R-55); saving one value refreshes the rows. */
    private val rowEditor = IntakeRowEditor(intakeRepo, viewModelScope, savedState) { saved ->
        _uiState.update { state ->
            if (state is YourDataUiState.Content) state.copy(intake = state.intake.updatedWith(saved)) else state
        }
        refresh()
    }
    val editor: StateFlow<IntakeRowEditorState> = rowEditor.state

    // The server accepts a date within one day of UTC today, so it is the UTC date.
    private fun today(): LocalDate = clock.now().toLocalDateTime(TimeZone.UTC).date

    init {
        load()
    }

    fun onEvent(event: YourDataEvent) {
        when (event) {
            YourDataEvent.Load, YourDataEvent.Retry -> load()
            YourDataEvent.Refresh -> refresh()
            YourDataEvent.OpenSheet -> openSheet()
            is YourDataEvent.PickLevel -> pickLevel(event.level)
            YourDataEvent.CloseSheet -> setDraft(null)
            YourDataEvent.HandoverShown -> acknowledgeHandover()
        }
    }

    fun onEditorEvent(event: IntakeRowEvent) = rowEditor.onEvent(event)

    private fun load() {
        _uiState.value = YourDataUiState.Loading
        loadJob?.cancel()
        loadJob = viewModelScope.launch { _uiState.value = fetch() }
    }

    private fun refresh() {
        if (loadJob?.isActive == true) return
        if (_uiState.value !is YourDataUiState.Content) return load()
        loadJob = viewModelScope.launch {
            val fresh = fetch() as? YourDataUiState.Content ?: return@launch
            _uiState.update { state ->
                if (state is YourDataUiState.Content) {
                    // A level that became measured has no editor: its open draft closes silently (R-14).
                    if (fresh.activityMeasured) savedState.remove<String>(KEY_DRAFT)
                    fresh.copy(
                        sheet = state.sheet.takeUnless { fresh.activityMeasured },
                        savingLevel = state.savingLevel,
                    )
                } else {
                    state
                }
            }
        }
    }

    /** The plan list is required; a failed block list only drops the block-only rows. */
    private suspend fun fetch(): YourDataUiState = coroutineScope {
        // The four reads are independent: one round trip of waiting instead of four in a row.
        val planRead = async { coach.planInputs(PlanInputKind.Plan, today()) }
        val blockRead = async { coach.planInputs(PlanInputKind.Block, today()) }
        val intakeRead = async { intakeRepo.get().getOrNull() }
        val derivedRead = async { coach.derivedValues(today()).getOrNull() }
        val plan = planRead.await()
        val block = blockRead.await()
        val intake = intakeRead.await()
        val derived = derivedRead.await()
        val planRows = plan.getOrNull()?.rows()
        val blockRows = block.getOrNull()?.rows()
        when {
            planRows == null && blockRows == null ->
                if (plan.appErrorOrNull() == AppError.Network) YourDataUiState.Offline else YourDataUiState.Error

            else -> {
                // The intake and the derived values only enrich the screen: a failure leaves them out.
                val handover = derived?.totalExpenditure?.handover == true && !handoverAcknowledged
                val rows = mergeRows(planRows.orEmpty(), blockRows.orEmpty())
                val basis = rows.firstOrNull { it.key == PlanInputKey.ActivityLevel }?.basis
                YourDataUiState.Content(
                    rows = rows,
                    sheet = if (basis == null) restoredDraft() else dropDraft(),
                    activityFigure = derived?.activityLevel?.sources?.let { sources ->
                        when (basis) {
                            ActivityBasis.Steps -> sources.stepsAvg
                            ActivityBasis.ActiveKcal -> sources.activeKcalAvg
                            null -> null
                        }?.roundToInt()
                    },
                    intake = IntakeSummary.of(intake, derived),
                    intakeSourcedKeys = buildSet {
                        if (derived?.experience?.source == ExperienceSource.Intake) add(PlanInputKey.Experience)
                        if (derived?.totalExpenditure?.source ==
                            DerivedSource.Intake
                        ) {
                            add(PlanInputKey.TotalExpenditure)
                        }
                    },
                    showHandover = handover,
                    handoverKcal = derived?.totalExpenditure?.kcal.takeIf { handover },
                )
            }
        }
    }

    private fun acknowledgeHandover() {
        val content = _uiState.value as? YourDataUiState.Content ?: return
        if (!content.showHandover || handoverAcknowledged) return
        handoverAcknowledged = true
        viewModelScope.launch {
            // On failure the note may come back once more; better than losing it unseen.
            if (intakeRepo.acknowledgeMaintenanceHandover().isFailure) handoverAcknowledged = false
        }
    }

    private fun dropDraft(): ActivityLevel? {
        savedState.remove<String>(KEY_DRAFT)
        return null
    }

    private fun restoredDraft(): ActivityLevel? = savedState.get<String>(KEY_DRAFT)
        ?.let { name -> ActivityLevel.entries.firstOrNull { it.name == name } }

    private fun openSheet() {
        val content = _uiState.value as? YourDataUiState.Content ?: return
        val text = (
            content.rows.firstOrNull {
                it.key == PlanInputKey.ActivityLevel
            }?.value as? PlanInputValue.Text
            )?.text
        val normalized = text?.filter { it.isLetter() }?.lowercase()
        val current = ActivityLevel.entries.firstOrNull { it.name.lowercase() == normalized }
        setDraft(content.sheet ?: current ?: ActivityLevel.Moderate)
    }

    private fun setDraft(level: ActivityLevel?) {
        if (level == null) savedState.remove<String>(KEY_DRAFT) else savedState[KEY_DRAFT] = level.name
        _uiState.update { state -> if (state is YourDataUiState.Content) state.copy(sheet = level) else state }
    }

    private fun pickLevel(level: ActivityLevel) {
        val content = _uiState.value as? YourDataUiState.Content ?: return
        if (content.sheet == null || content.savingLevel) return
        _uiState.value = content.copy(savingLevel = true)
        viewModelScope.launch {
            val result = coach.confirm(today(), level)
            if (result.isSuccess) {
                savedState.remove<String>(KEY_DRAFT)
                val fresh = fetch() as? YourDataUiState.Content
                _uiState.update { state ->
                    if (state is YourDataUiState.Content) {
                        (fresh ?: state).copy(sheet = null, savingLevel = false)
                    } else {
                        state
                    }
                }
            } else {
                _uiState.update { state ->
                    if (state is YourDataUiState.Content) state.copy(savingLevel = false) else state
                }
                effectChannel.send(YourDataEffect.SaveFailed(result.appErrorOrNull() == AppError.Network))
            }
        }
    }

    private companion object {
        const val KEY_DRAFT = "your_data_activity_draft"
    }
}
