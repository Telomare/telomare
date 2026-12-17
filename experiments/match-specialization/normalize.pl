# Compare reachable, printed, erased IR in call order. ppProgram omits
# origin metadata. Its generated local names have the forms p_N and v_N.
use strict;
use warnings;

my %blocks;
my $name;
while (<>) {
    if (/^#(\d+) /) { $name = $1 }
    elsif (/^main/) { $name = "main" }
    $blocks{$name} .= $_;
}

my @queue = ("main");
my %seen;
sub number {
    my $id = shift;
    unless (exists $seen{$id}) {
        $seen{$id} = scalar keys %seen;
        push @queue, $id;
    }
    return $seen{$id};
}
while (@queue) {
    my $id = shift @queue;
    my $block = $blocks{$id} // die "missing block $id";
    my %local;
    $block =~ s{\b([pv]_\d+)\b}{"x".($local{$1} //= scalar keys %local)}eg;
    $block =~ s{#(\d+)}{"#".number($1)}eg;
    $block =~ s/\@Delayed\./\@Consumer./g;
    print $block;
}
