"""Tests der Failover-Entscheidung (reine Funktion, kein Netz, kein Board)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import llm_failover as failover
from llm_failover import decide, classify

# Tests sollen unabhaengig von der Standardkette sein.
failover.CHAIN = ["openhands/deepseek-v4-flash",
                  "openhands/deepseek-v4.1-flash",
                  "openhands/deepseek-v4-pro"]

A = "openhands/deepseek-v4-flash"
B = "openhands/deepseek-v4.1-flash"
C = "openhands/deepseek-v4-pro"

fails = []


def check(name, got, want):
    ok = got == want
    print("  %-58s %s" % (name, "OK" if ok else "FEHLER (got=%r want=%r)" % (got, want)))
    if not ok:
        fails.append(name)


print("decide():")
# Modell laeuft -> nie wechseln
check("aktuell OK -> bleiben", decide(A, {A: None, B: None, C: None}), None)
# Modell fehlt -> naechstes gutes
check("A fehlt, B gut -> B", decide(A, {A: "model", B: None, C: None}), B)
check("A+B fehlen, C gut -> C", decide(A, {A: "model", B: "model", C: None}), C)
check("A fehlt, B auth -> C", decide(A, {A: "model", B: "auth", C: None}), C)
# Nichts verfuegbar
check("A fehlt, alle anderen fehlen -> bleiben", decide(A, {A: "model", B: "model", C: "model"}), None)
# KEY KAPUTT: niemals umschalten (das ist der 04.12.-Fall)
check("A auth -> NICHT wechseln", decide(A, {A: "auth", B: None, C: None}), None)
check("A auth, alles andere gut -> NICHT wechseln", decide(A, {A: "auth", B: None, C: None}), None)
# Unklar (Netz/429) -> abwarten
check("A other -> abwarten", decide(A, {A: "other", B: None, C: None}), None)
# Nie auf sich selbst
check("A fehlt, B fehlt -> nicht A", decide(A, {A: "model", B: "model", C: None}), C)

print("\nclassify():")
check("AuthenticationError -> auth",
      classify({"type": "LLMAuthenticationError", "message": "Invalid API key provided."}), "auth")
check("token_not_found -> auth",
      classify({"type": "APIError", "message": "token_not_found_in_db"}), "auth")
check("model not available -> model",
      classify({"type": "APIError",
                "message": "The requested model 'x' is not available for this API key"}), "model")
check("invalid model -> model",
      classify({"type": "APIError", "message": "invalid model name"}), "model")
check("Timeout -> other",
      classify({"type": "Timeout", "message": "connection timed out"}), "other")
check("kein Fehler -> None", classify(None), None)

print("\nERGEBNIS:", "alle gruen" if not fails else "%d FEHLER: %s" % (len(fails), fails))
sys.exit(1 if fails else 0)
