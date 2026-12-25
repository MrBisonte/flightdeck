"""The maps are a documented domain, the same as characters and bosses."""
from helpers import Recording


def test_dim_map_describes_every_map(warehouse_of):
    con = warehouse_of(Recording())
    rows = con.execute("SELECT map_key, description FROM dim_map ORDER BY map_key").fetchall()
    assert [key for key, _ in rows] == ["bastion", "castle", "cavern", "forest", "maze"]
    assert all(description for _, description in rows)


def test_coverage_names_the_maps_nobody_played(warehouse_of):
    recording = Recording()
    recording.beat(map="cavern")
    con = warehouse_of(recording)
    row = con.execute("SELECT documented, exercised, never_seen FROM dimension_coverage "
                      "WHERE dimension = 'map'").fetchone()
    assert row == (5, 1, ["bastion", "castle", "forest", "maze"])


def test_coverage_counts_documented_values_only(warehouse_of):
    """A value nobody documented is in unknown_values. Counted here it would
    read as 2 of 5 characters played when one was."""
    recording = Recording()
    recording.beat()
    recording.beat(char="paladin")
    con = warehouse_of(recording)
    row = con.execute("SELECT documented, exercised FROM dimension_coverage "
                      "WHERE dimension = 'char'").fetchone()
    assert row == (5, 1)
