package io.github.lopezjavier.appfitness.domain.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** DB values of `public.muscle_group`. */
@Serializable
enum class MuscleGroup {
    @SerialName("chest")
    Chest,

    @SerialName("back")
    Back,

    @SerialName("shoulders")
    Shoulders,

    @SerialName("biceps")
    Biceps,

    @SerialName("triceps")
    Triceps,

    @SerialName("forearms")
    Forearms,

    @SerialName("quads")
    Quads,

    @SerialName("hamstrings")
    Hamstrings,

    @SerialName("glutes")
    Glutes,

    @SerialName("calves")
    Calves,

    @SerialName("core")
    Core,

    @SerialName("adductors")
    Adductors,

    @SerialName("full_body")
    FullBody,
    ;

    /** DB key of the group, as stored in `weekly_sets`, `sessions_per_muscle` and `sessions.focus`. */
    val key: String get() = if (this == FullBody) "full_body" else name.lowercase()
}

/** A catalogue [exercise] that can stand in for another one, with its [similarity] in (0, 1] (ADR-83). */
data class ExerciseAlternative(val exercise: Exercise, val similarity: Double)

/** DB values of `public.exercise_metric_type`; each one maps to a [SetEntry] variant (see `SetEntryMapping.kt`). */
@Serializable
enum class ExerciseMetricType {
    @SerialName("weight_reps")
    WeightReps,

    @SerialName("reps_only")
    RepsOnly,

    @SerialName("duration")
    Duration,

    @SerialName("weight_duration")
    WeightDuration,

    @SerialName("distance_duration")
    DistanceDuration,

    @SerialName("bodyweight")
    Bodyweight,

    @SerialName("assisted")
    Assisted,

    @SerialName("weighted")
    Weighted,

    @SerialName("steps_duration")
    StepsDuration,

    @SerialName("floors_duration")
    FloorsDuration,
}

/** DB values of `public.movement_pattern` (ADR-78); data for the coach, optional on custom exercises. */
@Serializable
enum class MovementPattern {
    @SerialName("squat")
    Squat,

    @SerialName("hinge")
    Hinge,

    @SerialName("lunge")
    Lunge,

    @SerialName("horizontal_push")
    HorizontalPush,

    @SerialName("vertical_push")
    VerticalPush,

    @SerialName("horizontal_pull")
    HorizontalPull,

    @SerialName("vertical_pull")
    VerticalPull,

    @SerialName("carry")
    Carry,

    @SerialName("core")
    Core,

    @SerialName("isolation")
    Isolation,

    @SerialName("shoulder_abduction")
    ShoulderAbduction,

    @SerialName("cardio")
    Cardio,

    @SerialName("other")
    Other,
}

/**
 * Row of `public.exercises`. Catalog rows have a [key] and no [name] (the Spanish name lives in the client library,
 * ADR-38); custom rows have a [name] and no key.
 */
data class Exercise(
    val id: String,
    val key: String?,
    val name: String?,
    val muscleGroup: MuscleGroup,
    val secondaryMuscles: List<MuscleGroup>,
    val equipment: Equipment,
    val metricType: ExerciseMetricType,
    val isCustom: Boolean,
    /** The logged weight is per hand/side: volume counts it twice (1RM is never doubled, 04 §4.7). */
    val perHand: Boolean = false,
    val movementPattern: MovementPattern? = null,
    /** False for work that cannot carry a strength set (mat Pilates, bird dog): H1 and the folder review skip it. */
    val countsAsStrength: Boolean = true,
)

/** Cardio work (by movement pattern, cardio equipment or a distance/steps/floors metric): never part of Fuerza. */
val Exercise.isCardioWork: Boolean
    get() = movementPattern == MovementPattern.Cardio ||
        equipment.isCardio ||
        metricType in CARDIO_METRICS

private val CARDIO_METRICS = setOf(
    ExerciseMetricType.DistanceDuration,
    ExerciseMetricType.StepsDuration,
    ExerciseMetricType.FloorsDuration,
)

/** Client library entry of one catalog exercise (Spanish texts from the RepDB bundle). */
data class ExerciseInfo(
    val key: String,
    val name: String,
    val description: String,
    val instructions: List<String>,
    val tips: List<String>,
    /** False for the exercises that ship a single image (start pose only): no peak image, no crossfade. */
    val hasPeak: Boolean = true,
)

/** What the UI lists: an [exercise] with the [name] to show (never blank) and whether the library has media for it. */
data class CatalogExercise(val exercise: Exercise, val name: String, val hasMedia: Boolean) {
    val id: String get() = exercise.id
}

/** One exercise for the detail screen: [name] is blank when neither the library nor the row has one. */
data class ExerciseDetail(val exercise: Exercise, val name: String, val info: ExerciseInfo?)
