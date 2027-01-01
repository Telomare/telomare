// How large do Pareto frontiers grow when a compiler keeps every useful
// implementation? Programs are random trees of sequences and forks, and each
// leaf offers three implementations with invented costs. The result says
// something about the algorithm and nothing about real programs.
//   c++ -O2 -o search bench/model/search.cpp && ./search
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <memory>
#include <random>
#include <tuple>
#include <vector>

struct Cost {
  double time, size, peak, kept;  // memory: high-water mark, and what stays
};
using Frontier = std::vector<Cost>;

// Every operator is monotone in every field, so a dominated implementation
// can never be part of a better program.
Cost sequence(Cost a, Cost b) {
  return {a.time + b.time, a.size + b.size, std::max(a.peak, a.kept + b.peak),
          a.kept + b.kept};
}
Cost fork(Cost a, Cost b) {
  return {std::max(a.time, b.time) + 40, a.size + b.size, a.peak + b.peak,
          a.kept + b.kept};
}

struct Tree {
  enum { Leaf, Sequence, Fork } kind = Leaf;
  Frontier choices;
  std::unique_ptr<Tree> left, right;
};
Cost combine(const Tree& t, Cost a, Cost b) {
  return t.kind == Tree::Fork ? fork(a, b) : sequence(a, b);
}

std::mt19937 rng;
double uniform(double a, double b) {
  return std::uniform_real_distribution<double>(a, b)(rng);
}
std::unique_ptr<Tree> generate(int sites) {
  auto t = std::make_unique<Tree>();
  if (sites == 1) {
    double time = std::floor(uniform(200, 4000)), size = std::floor(uniform(10, 60)),
           peak = std::floor(uniform(5, 300)), kept = std::floor(peak / 4);
    t->choices.push_back({time, size, peak, kept});
    // Faster but larger, as inlining is.
    t->choices.push_back({std::floor(time * uniform(.4, .9)),
                          std::floor(size * uniform(1.3, 3)), peak, kept});
    // Faster but hungrier, as sharing is.
    t->choices.push_back({std::floor(time * uniform(.6, .95)),
                          size + std::floor(uniform(0, 15)),
                          std::floor(peak * uniform(1.5, 6)),
                          std::floor(peak * uniform(.3, 1.5))});
    return t;
  }
  int left = sites > 64 ? sites / 2 : 1 + rng() % (sites - 1);
  t->kind = uniform(0, 1) < .25 ? Tree::Fork : Tree::Sequence;
  t->left = generate(left);
  t->right = generate(sites - left);
  return t;
}
int depth(const Tree& t) {
  return t.kind == Tree::Leaf ? 0 : 1 + std::max(depth(*t.left), depth(*t.right));
}
void collect(const Tree& t, std::vector<const Tree*>& leaves) {
  if (t.kind == Tree::Leaf) return leaves.push_back(&t);
  collect(*t.left, leaves);
  collect(*t.right, leaves);
}
using Choice = std::map<const Tree*, int>;
Cost evaluate(const Tree& t, Choice& choice) {
  if (t.kind == Tree::Leaf) return t.choices[choice[&t]];
  Cost a = evaluate(*t.left, choice), b = evaluate(*t.right, choice);
  return combine(t, a, b);
}

struct Search {
  double size_limit, peak_limit;
  bool memory;   // Must plans fit in memory, or do we only look at size?
  double slack;  // Allowed relative loss of time at each node. 0 is exact.
  size_t largest = 0;
  bool gave_up = false;

  // Replace a plan only by one that needs no more of any limited resource and
  // is at most slightly slower. Then whatever fits around the first also fits
  // around the second. Rounding a resource instead could lose the only plan
  // that meets a limit.
  Frontier prune(Frontier all) {
    std::sort(all.begin(), all.end(), [](const Cost& a, const Cost& b) {
      return std::tie(a.size, a.time, a.peak, a.kept) <
             std::tie(b.size, b.time, b.peak, b.kept);
    });
    Frontier kept;
    for (Cost c : all) {
      auto replaces = [&](const Cost& k) {
        return k.time <= c.time * (1 + slack) &&
               (!memory || (k.peak <= c.peak && k.kept <= c.kept));
      };
      // Without memory the latest plan is always the fastest so far.
      if (memory ? std::any_of(kept.rbegin(), kept.rend(), replaces)
                 : !kept.empty() && replaces(kept.back())) continue;
      kept.push_back(c);
    }
    largest = std::max(largest, kept.size());
    return kept;
  }
  Frontier solve(const Tree& t) {
    if (t.kind == Tree::Leaf) return prune(t.choices);
    Frontier a = solve(*t.left), b = solve(*t.right), both;
    if (gave_up || a.size() * b.size() > 20000000 || a.size() + b.size() > 30000) {
      gave_up = true;
      return {};
    }
    for (Cost x : a)
      for (Cost y : b) {
        Cost c = combine(t, x, y);
        if (c.size <= size_limit && (!memory || c.peak <= peak_limit)) both.push_back(c);
      }
    return prune(std::move(both));
  }
};
Cost fastest(const Frontier& f) {
  return *std::min_element(f.begin(), f.end(), [](Cost a, Cost b) { return a.time < b.time; });
}

// One site after another takes its fastest choice that still fits.
double greedy(const Tree& t, const std::vector<const Tree*>& leaves, double size, double peak) {
  Choice choice;
  for (const Tree* leaf : leaves) {
    int best = 0;
    double time = evaluate(t, choice).time;
    for (int i = 1; i < 3; i++) {
      choice[leaf] = i;
      Cost c = evaluate(t, choice);
      if (c.size <= size && c.peak <= peak && c.time < time) best = i, time = c.time;
    }
    choice[leaf] = best;
  }
  return evaluate(t, choice).time;
}
double exhaustive(const Tree& t, const std::vector<const Tree*>& leaves, double size, double peak) {
  double best = INFINITY;
  int total = std::pow(3, leaves.size());
  for (int n = 0; n < total; n++) {
    Choice choice;
    int rest = n;
    for (const Tree* leaf : leaves) choice[leaf] = rest % 3, rest /= 3;
    Cost c = evaluate(t, choice);
    if (c.size <= size && c.peak <= peak) best = std::min(best, c.time);
  }
  return best;
}

struct Problem {
  std::unique_ptr<Tree> tree;
  std::vector<const Tree*> leaves;
  double size, peak;
  Problem(int sites, int seed) {
    rng.seed(1000 * seed + sites);
    tree = generate(sites);
    collect(*tree, leaves);
    Choice first;
    Cost base = evaluate(*tree, first);
    size = 1.4 * base.size;
    peak = 1.5 * base.peak;
  }
};

// The faster choice on the left leaves no room for the one on the right.
void tight() {
  Tree t;
  t.kind = Tree::Sequence;
  t.left = std::make_unique<Tree>();
  t.right = std::make_unique<Tree>();
  t.left->choices = {{2, 100, 1, 0}, {1, 101, 1, 0}, {300, 10, 1, 0}};
  t.right->choices = {{1, 1, 1, 0}};
  for (double slack : {0., .05}) {
    Frontier f = Search{101, 10, true, slack}.solve(t);
    if (f.empty() || fastest(f).time != 3) abort();
  }
}

int main() {
  tight();
  int agree = 0, close = 0, bound = 0;
  for (int seed = 0; seed < 200; seed++) {
    Problem p(2 + seed % 8, seed);
    double best = exhaustive(*p.tree, p.leaves, p.size, p.peak);
    auto solve = [&](bool memory, double slack) {
      return fastest(Search{p.size, p.peak, memory, slack}.solve(*p.tree));
    };
    agree += solve(true, 0).time == best;
    Cost c = solve(true, .05 / depth(*p.tree));
    // Slack compounds with depth, so 5% becomes e^0.05 at most.
    close += c.size <= p.size && c.peak <= p.peak && c.time <= best * std::exp(.05);
    bound += solve(false, 0).time <= best;
  }
  printf("Of 200 small programs, exact search agrees with enumeration on %d,\n"
         "slack keeps the limits and the promised time on %d, and\n"
         "ignoring memory gives a lower bound on %d.\n", agree, close, bound);
  printf("Largest list and seconds, worst of 5 programs\n");
  for (int sites : {5, 10, 20, 40, 80, 160}) {
    struct { bool memory; double slack; const char* name; } modes[] = {
        {true, 0, "all limits, exact"}, {true, .05, "all limits, time within 5%"},
        {false, 0, "without memory"}};
    double best[5] = {}, lower[5] = {};
    for (auto mode : modes) {
      size_t largest = 0;
      double seconds = 0;
      int solved = 0, fits = 0;
      for (int seed = 0; seed < 5; seed++) {
        Problem p(sites, seed);
        Search search{p.size, p.peak, mode.memory, mode.slack / depth(*p.tree)};
        auto start = std::chrono::steady_clock::now();
        Frontier f = search.solve(*p.tree);
        seconds = std::max(seconds, std::chrono::duration<double>(
                                        std::chrono::steady_clock::now() - start).count());
        largest = std::max(largest, search.largest);
        if (search.gave_up) continue;
        solved++;  // The base program fits, so the list has at least one entry.
        Cost c = fastest(f);
        fits += c.peak <= p.peak;
        if (!mode.memory) lower[seed] = c.time;
        else if (!best[seed]) best[seed] = c.time;
      }
      printf("%4d sites, %-27s solved %d of 5, list %6zu, %7.3f s", sites, mode.name,
             solved, largest, seconds);
      if (!mode.memory) printf(", and %d of the plans fit in memory", fits);
      printf("\n");
    }
    double worst = 0, sum = 0, gap = 0;
    int known = 0;
    for (int seed = 0; seed < 5; seed++) {
      Problem p(sites, seed);
      double found = greedy(*p.tree, p.leaves, p.size, p.peak);
      gap = std::max(gap, found / lower[seed] - 1);
      if (!best[seed]) continue;
      known++;
      worst = std::max(worst, found / best[seed] - 1);
      sum += found / best[seed] - 1;
    }
    if (known) printf("%4d sites, greedy is slower by %.0f%% on average and %.0f%% at worst, of %d\n",
                      sites, 100 * sum / known, 100 * worst, known);
    printf("%4d sites, greedy is at most %.0f%% above the lower bound\n", sites, 100 * gap);
    fflush(stdout);
  }
}
