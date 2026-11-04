import com.android.apksig.ApkVerifier;
import com.android.apksig.SigningCertificateLineage;
import java.io.File;
import java.security.MessageDigest;
import java.security.cert.X509Certificate;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Small apksig bridge used by inspect-play-store-compatibility.py. */
public final class InspectApkLineage {
    private static String sha256(X509Certificate certificate) throws Exception {
        byte[] digest = MessageDigest.getInstance("SHA-256").digest(certificate.getEncoded());
        StringBuilder out = new StringBuilder();
        for (byte value : digest) out.append(String.format("%02x", value));
        return out.toString();
    }

    private static String lineageValue(SigningCertificateLineage lineage) throws Exception {
        if (lineage == null) return "LINEAGE\tABSENT\t0";
        StringBuilder out = new StringBuilder("LINEAGE\tPRESENT\t").append(lineage.size());
        for (X509Certificate certificate : lineage.getCertificatesInLineage()) {
            out.append('\t').append(sha256(certificate));
        }
        return out.toString();
    }

    public static void main(String[] args) throws Exception {
        Map<String, SigningCertificateLineage> lineages = new LinkedHashMap<>();
        for (String path : args) {
            ApkVerifier.Result result = new ApkVerifier.Builder(new File(path)).build().verify();
            System.out.println("APK\t" + path);
            System.out.println("VERIFIED\t" + result.isVerified() + "\tV3\t" + result.isVerifiedUsingV3Scheme());
            List<X509Certificate> signers = result.getSignerCertificates();
            for (int index = 0; index < signers.size(); index++) {
                System.out.println("SIGNER\t" + index + "\t" + sha256(signers.get(index)));
            }
            SigningCertificateLineage lineage = result.getSigningCertificateLineage();
            lineages.put(path, lineage);
            System.out.println(lineageValue(lineage));
            if (lineage != null) {
                int index = 0;
                for (X509Certificate certificate : lineage.getCertificatesInLineage()) {
                    SigningCertificateLineage.SignerCapabilities capabilities =
                            lineage.getSignerCapabilities(certificate);
                    System.out.println("CAPABILITY\t" + index + "\t"
                            + capabilities.hasInstalledData() + "\t"
                            + capabilities.hasSharedUid() + "\t"
                            + capabilities.hasPermission() + "\t"
                            + capabilities.hasRollback() + "\t"
                            + capabilities.hasAuth());
                    index++;
                }
            }
        }
        if (lineages.size() >= 2) {
            String[] paths = lineages.keySet().toArray(new String[0]);
            for (int left = 0; left < paths.length; left++) {
                for (int right = left + 1; right < paths.length; right++) {
                    SigningCertificateLineage leftLineage = lineages.get(paths[left]);
                    SigningCertificateLineage rightLineage = lineages.get(paths[right]);
                    if (leftLineage != null && rightLineage != null) {
                        boolean leftToRight = SigningCertificateLineage.checkLineagesCompatibility(
                                leftLineage, rightLineage);
                        boolean rightToLeft = SigningCertificateLineage.checkLineagesCompatibility(
                                rightLineage, leftLineage);
                        System.out.println("PAIR_COMPAT\t" + paths[left] + "\t" + paths[right]
                                + "\t" + leftToRight + "\t" + rightToLeft);
                    }
                }
            }
        }
    }
}
