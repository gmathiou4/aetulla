"""Live check: does the extraction prompt keep negations in English, Greek and Greeklish?
Run it by hand against the rebuilt mem0 container, from the project folder, once per rule:
  default rule:
    docker exec -i -e MEM0_EXTRACTION_RULES= <mem0-container> python3 - < lib/extraction_live_check.py
  Greeklish rule (the example in .env.example):
    docker exec -i -e "MEM0_EXTRACTION_RULES=Preserve negations exactly; Greeklish 'den/dn' = not." <mem0-container> python3 - < lib/extraction_live_check.py
It only calls the model and prints the raw answers; no memory is written. A person judges the negations.
Pass: with the Greeklish rule all three languages keep their negations; with the default rule
English and Greek keep them, and Greeklish is only reported.
Temperature is 0 here, so this approximates Mem0's own call."""

from app.utils.memory import extraction_prompt
from app.utils.categorization import _complete


def run_check():
    prompt = extraction_prompt()
    if prompt is None:
        print("extraction_prompt() returned None")
        return

    # First-person facts: Mem0's prompt only extracts facts about the user. The last one in each list is positive.
    english_sentences = [
        "I don't eat meat.",
        "I never drink coffee in the evening.",
        "I am not allergic to nuts.",
        "I don't have a car.",
        "I don't play tennis anymore.",
        "I like hiking.",
    ]
    greek_sentences = [
        "Δεν τρώω κρέας.",
        "Δεν πίνω ποτέ καφέ το βράδυ.",
        "Δεν είμαι αλλεργικός στα καρύδια.",
        "Δεν έχω αυτοκίνητο.",
        "Δεν παίζω πια τένις.",
        "Μου αρέσει η πεζοπορία.",
    ]
    greeklish_sentences = [
        "Den troo kreas.",
        "Den pino pote kafe to vrady.",
        "Dn eimai allergikos sta karydia.",
        "Den exo aftokinito.",
        "Dn paizo pia tenis.",
        "Mou aresei i pezoporia.",
    ]

    all_sentences = [
        ("English", english_sentences),
        ("Greek", greek_sentences),
        ("Greeklish", greeklish_sentences),
    ]

    print(f"Prompt ends with: {prompt[-80:]!r}")
    print()

    for lang, sentences in all_sentences:
        print(f"=== {lang} ===")
        for sentence in sentences:
            messages = [
                {"role": "system", "content": prompt},
                {"role": "user", "content": "Input:\nuser: " + sentence},
            ]
            raw = _complete(messages)
            print(f"  [{lang}] {sentence}")
            print(f"  -> {raw}")


if __name__ == "__main__":
    run_check()
