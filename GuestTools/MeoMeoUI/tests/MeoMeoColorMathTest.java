package dev.meomeoplayer.ui;

public final class MeoMeoColorMathTest {
    public static void main(String[] args) {
        equal(0, MeoMeoColorMath.modulatedAlpha(0x00ffffff, 255));
        equal(96, MeoMeoColorMath.modulatedAlpha(0x60ffffff, 255));
        equal(48, MeoMeoColorMath.modulatedAlpha(0x60ffffff, 128));
        equal(128, MeoMeoColorMath.modulatedAlpha(0xffffffff, 128));
        equal(0, MeoMeoColorMath.modulatedAlpha(0xffffffff, -1));
        equal(255, MeoMeoColorMath.modulatedAlpha(0xffffffff, 999));
        equal(96, MeoMeoColorMath.modulatedAlpha(0x60ffffff, 255));
        System.out.println("MeoMeoColorMathTest: PASS");
    }

    private static void equal(int expected, int actual) {
        if (expected != actual) throw new AssertionError(expected + " != " + actual);
    }
}
