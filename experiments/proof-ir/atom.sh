# Control experiment. Ask the existing prover for the length fact when
# the final condition is still an opaque atom.
sed -e 's/^module Surface.Prove /module AtomVariant /' \
    -e '/^holds ::/,/^execBlock ::/s/SAt _ -> pure False/SAt a -> entails (lsub (lvar a) (lconst 1))/' \
    src/Surface/Prove.hs > "$work/AtomVariant.hs"
grep -q 'SAt a -> entails (lsub (lvar a)' "$work/AtomVariant.hs"
