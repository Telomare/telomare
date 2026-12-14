"""Add a session selector to a temporary copy containing the charge patch."""
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
path = Path("arena/Backend/Arena/Prediction.hs")
old = path.read_text()
new = (root / path).read_text()
assert old != new
baseline = old[old.index("data Totals ="):]
names = "Totals|Cost|charge|plain|tailStep|primitive|dispatch|predict"
baseline = re.sub(r"(?<!\.)\b(" + names + r")\b", r"\1Base", baseline)
(root / path).write_text(new.replace("predict) where", "predict, predictBase) where") + "\n" + baseline)
session = root / "src/Backend/Arena/Checked.hs"
s = session.read_text().replace("import qualified Backend.Arena.Prediction", "import System.Environment (getEnv)\nimport qualified Backend.Arena.Prediction")
s = s.replace("!(W.Workspace RealWorld)", "!(W.Workspace RealWorld) !Bool")
s = s.replace("  pure (Session session l ws)", '  fast <- liftIO ((== "fast") <$> getEnv "CHARGE")\n  pure (Session session l ws fast)')
s = s.replace("advance (Session session l ws)", "advance (Session session l ws fast)")
session.write_text(s.replace("W.predict ws root k", "(if fast then W.predict else W.predictBase) ws root k"))
