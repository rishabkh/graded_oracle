# Where our trained models are kept (28 Dec 2026). Sourced by every job that
# loads one, so the place is written down once.
#
# Cannon's scratch deletes files after 60 days, so on 28 Dec the models were
# copied to the lab's own storage. Our current model was copied whole and
# compared file by file (job 5698269: no difference). Of the other models the
# small trained part ("adapter") was copied, 34 of 38; merge.sbatch makes the
# full model again from one. v1, v3, v4a and v4b are gone: scratch had
# already emptied their folders on 10 Dec.
#
# A new model is still written to scratch first. Copy it here within 60 days.
OUR_MODELS="${OUR_MODELS:-/n/holylabs/amin_lab/Lab/$USER/hardware-formal-disco/runs}"
CURRENT_MODEL="$OUR_MODELS/good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05_seed2/merged"

# the copy of one of our models on scratch, when there is one; any other
# path or name comes back as it is
kept_copy() {
    case "$1" in
        /n/netscratch/*/hardware-formal-disco/runs/*)
            if [ -e "$OUR_MODELS/${1#*/hardware-formal-disco/runs/}" ]; then
                echo "$OUR_MODELS/${1#*/hardware-formal-disco/runs/}"
                return
            fi ;;
    esac
    echo "$1"
}
