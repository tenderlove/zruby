# frozen_string_literal: true

require_relative "../../helper"

class TestRactorMakeShareable < ZRuby::TestCase
  def test_copy_leaves_the_original_alone
    inner = +"value"
    orig = { "Header" => inner, list: [+"a"] }
    copy = Ractor.make_shareable(orig, copy: true)

    assert_equal orig, copy
    refute_same orig, copy
    assert Ractor.shareable?(copy)
    assert copy["Header"].frozen?
    assert copy[:list].first.frozen?
    refute_same orig[:list], copy[:list]
    refute_same orig[:list].first, copy[:list].first
    refute orig[:list].first.frozen?
    refute orig.frozen?
    refute inner.frozen?
    refute Ractor.shareable?(orig)
  end

  def test_without_copy_freezes_in_place
    orig = { "a" => +"b" }
    assert_same orig, Ractor.make_shareable(orig)
    assert orig.frozen?
    assert orig["a"].frozen?
  end

  def test_copy_reaches_another_ractor
    shared = Ractor.make_shareable({ n: [1, 2] }, copy: true)
    assert Ractor.shareable?(shared)
    assert_equal [[1, 2], true], Ractor.new(shared) { |h| [h[:n], Ractor.shareable?(h)] }.value
  end
end
